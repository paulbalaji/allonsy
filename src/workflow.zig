const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli.zig");
const download = @import("download.zig");
const media_library = @import("library.zig");
const paths = @import("paths.zig");
const playback = @import("playback.zig");
const state = @import("state.zig");
const windows = @import("windows.zig");

const Allocator = std.mem.Allocator;
const fs = std.fs;
const eq = std.mem.eql;
var worker_signal: std.atomic.Value(u8) = .init(0);

fn rememberWorkerSignal(signal: c_int) callconv(.c) void {
    worker_signal.store(@intCast(signal), .monotonic);
}

fn rememberWindowsSignal(event: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL {
    // CTRL_C_EVENT and CTRL_BREAK_EVENT both interrupt the current run.
    if (event != 0 and event != 1) return 0;
    worker_signal.store(2, .monotonic);
    return 1;
}

const WorkerSignals = if (builtin.os.tag == .windows) struct {
    fn install() !@This() {
        try std.os.windows.SetConsoleCtrlHandler(rememberWindowsSignal, true);
        return .{};
    }

    fn restore(_: @This()) void {
        std.os.windows.SetConsoleCtrlHandler(rememberWindowsSignal, false) catch {};
    }
} else struct {
    interrupt: std.posix.Sigaction,
    terminate: std.posix.Sigaction,

    fn install() !@This() {
        var previous: @This() = undefined;
        const handler: std.posix.Sigaction = .{ .handler = .{ .handler = rememberWorkerSignal }, .mask = std.mem.zeroes(std.posix.sigset_t), .flags = 0 };
        std.posix.sigaction(std.posix.SIG.INT, &handler, &previous.interrupt);
        std.posix.sigaction(std.posix.SIG.TERM, &handler, &previous.terminate);
        return previous;
    }

    fn restore(previous: @This()) void {
        std.posix.sigaction(std.posix.SIG.INT, &previous.interrupt, null);
        std.posix.sigaction(std.posix.SIG.TERM, &previous.terminate, null);
    }
};

pub const App = struct {
    allocator: Allocator,
    env: *const std.process.EnvMap,
    home: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store: state.Store,
    bundled: ?download.BundledTools = null,
    live_output: bool = true,

    pub fn init(allocator: Allocator, env: *const std.process.EnvMap, home: []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !App {
        return .{
            .allocator = allocator,
            .env = env,
            .home = home,
            .stdout = stdout,
            .stderr = stderr,
            .store = try state.Store.open(allocator, env, home),
        };
    }

    pub fn findPrograms(self: App) !download.Programs {
        if (builtin.os.tag == .macos) {
            if (self.bundled) |bundle| {
                const yt_dlp = if (bundle.yt_dlp_version) |version|
                    @import("ytdlp_update.zig").activePath(self.allocator, self.store, version)
                else
                    null;
                return .{
                    .yt_dlp = yt_dlp orelse try bundle.find(self.allocator, "yt-dlp", self.stderr),
                    .ffmpeg = try bundle.find(self.allocator, "ffmpeg", self.stderr),
                    .deno = try bundle.find(self.allocator, "deno", self.stderr),
                };
            }
        }
        return download.findPrograms(self.allocator, self.env, self.home, self.stderr);
    }

    pub fn findFfmpeg(self: App, allocator: Allocator, stderr: *std.Io.Writer) ![]const u8 {
        if (self.bundled) |bundle| return bundle.find(allocator, "ffmpeg", stderr);
        return download.findFfmpeg(allocator, self.env, stderr);
    }

    pub fn downloadNow(self: App, request: cli.DownloadRequest) !u8 {
        const runner = try self.runnerLock();
        defer runner.close();
        const id = try self.enqueue(request);
        return self.runJobs(runner, &.{id}, null);
    }

    pub fn enqueue(self: App, request: cli.DownloadRequest) !u64 {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        var options = try self.jobOptions(data, request.profile, request.sources, request.options);
        if (request.disable_audio_extraction) options.audio_format = null;
        const id = try self.addJob(&data, request.sources, options);
        try self.store.save(data);
        try self.stdout.print("Queued #{d}\n", .{id});
        return id;
    }

    pub fn enqueueSeparately(self: App, request: cli.DownloadRequest) ![]u64 {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        const ids = try self.allocator.alloc(u64, request.sources.len);
        for (ids, 0..) |*id, index| {
            const source = request.sources[index..][0..1];
            var options = try self.jobOptions(data, request.profile, source, request.options);
            if (request.disable_audio_extraction) options.audio_format = null;
            id.* = try self.addJob(&data, source, options);
        }
        try self.store.save(data);
        return ids;
    }

    fn jobOptions(self: App, data: state.State, name: ?[]const u8, sources: []const []const u8, options: download.Options) !download.Options {
        var merged = try self.applyProfile(data, name, sources, options);
        merged.output_dir = try paths.destination(self.allocator, self.home, merged.output_dir);
        if (merged.cookies_file) |file| merged.cookies_file = try paths.absolute(self.allocator, self.home, file);
        if (merged.before_download) |file| merged.before_download = try paths.absolute(self.allocator, self.home, file);
        if (merged.after_download) |file| merged.after_download = try paths.absolute(self.allocator, self.home, file);
        if (merged.on_failure) |file| merged.on_failure = try paths.absolute(self.allocator, self.home, file);
        try download.validateOptions(merged);
        return merged;
    }

    fn applyProfile(self: App, data: state.State, name: ?[]const u8, sources: []const []const u8, options: download.Options) !download.Options {
        var merged = options;
        if (name) |profile_name| {
            const index = indexOfName(state.Profile, data.profiles.items, profile_name) orelse
                return self.report("Profile '{s}' does not exist", .{profile_name});
            merged = mergeOptions(data.profiles.items[index].options, options);
        } else {
            var matched: ?state.Profile = null;
            for (data.profiles.items) |preset| {
                for (sources) |source| {
                    if (!sourceMatchesProfile(source, preset)) break;
                } else {
                    if (matched == null or preset.match_url != null) matched = preset;
                    if (preset.match_url != null) break;
                }
            }
            if (matched) |preset| merged = mergeOptions(preset.options, options);
        }
        return merged;
    }

    pub fn inspectionOptions(self: App, source: []const u8, name: ?[]const u8, options: download.Options) !download.Options {
        const data = try self.readState();
        const merged = try self.applyProfile(data, name, &.{source}, options);
        return .{
            .cookies_file = if (merged.cookies_file) |file| try paths.absolute(self.allocator, self.home, file) else null,
            .cookies_browser = merged.cookies_browser,
            .headers = merged.headers,
            .extractor_args = merged.extractor_args,
        };
    }

    fn addJob(self: App, data: *state.State, sources: []const []const u8, options: download.Options) !u64 {
        const id = try data.allocateId();
        try data.jobs.append(self.allocator, .{ .id = id, .sources = sources, .options = options });
        return id;
    }

    pub fn queue(self: App, command: cli.QueueAction) !u8 {
        switch (command) {
            .add => |request| {
                _ = try self.enqueue(request);
                return 0;
            },
            .list => {
                const data = try self.readState();
                for (data.jobs.items) |job| {
                    try self.stdout.print("{d}\t{s}", .{ job.id, @tagName(job.status) });
                    if (job.exit_code) |status| try self.stdout.print(" ({d})", .{status});
                    for (job.sources) |source| try self.stdout.print("\t{s}", .{source});
                    try self.stdout.writeByte('\n');
                }
                return 0;
            },
            .run => |id| return self.runQueue(id),
            .pause, .cancel => |id| {
                try self.interruptJob(id, null, if (command == .pause) .pause else .cancel);
                return 0;
            },
            .log => |id| {
                const filename = try self.jobPath(self.allocator, id, "log");
                const file = fs.openFileAbsolute(filename, .{}) catch |err| switch (err) {
                    error.FileNotFound => return self.report("No log for job #{d}", .{id}),
                    else => return err,
                };
                defer file.close();
                var buffer: [8192]u8 = undefined;
                var reader = file.readerStreaming(&buffer);
                _ = try reader.interface.streamRemaining(self.stdout);
                return 0;
            },
            else => {},
        }

        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        switch (command) {
            .retry_failed => {
                var count: usize = 0;
                for (data.jobs.items) |*job| {
                    if (job.status != .failed) continue;
                    job.status = .queued;
                    job.exit_code = null;
                    count += 1;
                }
                if (count != 0) try self.store.save(data);
                try self.stdout.print("Queued {d} failed jobs\n", .{count});
            },
            .retry, .resume_job, .remove => |id| {
                const index = indexOfId(state.Job, data.jobs.items, id) orelse
                    return self.report("Job #{d} does not exist", .{id});
                const job = &data.jobs.items[index];
                if (job.status == .running) {
                    const runner = try self.runnerLock();
                    defer runner.close();
                    try self.recoverJob(&data, job);
                }
                if (command != .remove) {
                    const allowed: state.Status = if (command == .retry) .failed else .paused;
                    if (job.status != allowed) {
                        try self.store.save(data);
                        return self.report("Job #{d} is {s}", .{ id, @tagName(job.status) });
                    }
                    job.status = .queued;
                    job.exit_code = null;
                } else {
                    _ = data.jobs.orderedRemove(index);
                }
                try self.store.save(data);
                if (command == .remove) {
                    try self.removeJobFile(try self.jobPath(self.allocator, id, "jsonl"));
                    try self.removeJobFile(try self.jobPath(self.allocator, id, "log"));
                }
            },
            else => unreachable,
        }
        return 0;
    }

    pub fn interruptJob(self: App, id: u64, attempt: ?u64, action: download.Interruption) !void {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        const index = indexOfId(state.Job, data.jobs.items, id) orelse
            return self.report("Job #{d} does not exist", .{id});
        const job = &data.jobs.items[index];
        if (attempt) |expected| {
            if (job.attempt != expected or job.status != .running) return self.report("Job #{d} has changed. Refresh the queue.", .{id});
        }
        switch (job.status) {
            .queued, .paused => job.status = switch (action) {
                .pause => .paused,
                .cancel => .cancelled,
            },
            .running => {
                // A missing worker means this attempt was interrupted by a crash.
                // Record its outputs before applying the requested state transition.
                const runner = self.store.lockRunner() catch |err| switch (err) {
                    error.WouldBlock => {
                        if (job.interruption != null) return self.report("Job #{d} is already stopping", .{id});
                        job.interruption = action;
                        try self.store.save(data);
                        return;
                    },
                    else => return err,
                };
                defer runner.close();
                try self.drainWindowsWorker();
                const results = try self.jobPath(self.allocator, id, "jsonl");
                try recordResults(self.allocator, &data, id, results);
                job.interruption = null;
                job.status = if (action == .pause) .paused else .cancelled;
                try self.store.save(data);
                try self.removeJobFile(results);
                return;
            },
            .complete, .failed, .cancelled => return self.report("Job #{d} is {s}", .{ id, @tagName(job.status) }),
        }
        job.exit_code = null;
        try self.store.save(data);
    }

    pub fn runQueue(self: App, id: ?u64) !u8 {
        const runner = try self.runnerLock();
        defer runner.close();
        if (id) |selected| return self.runJobs(runner, &.{selected}, null);
        return self.runJobs(runner, null, null);
    }

    fn runJobs(self: App, runner: fs.File, requested: ?[]const u64, programs: ?download.Programs) !u8 {
        const ids = try self.pendingJobs(requested);
        if (ids.len == 0) return 0;

        const tools = programs orelse try self.findPrograms();
        worker_signal.store(0, .monotonic);
        const signals = try WorkerSignals.install();
        defer signals.restore();
        if (builtin.os.tag != .windows) {
            // Keep the worker lock in yt-dlp if Allonsy is killed before the child exits.
            _ = try std.posix.fcntl(runner.handle, std.posix.F.SETFD, 0);
        }
        var exit_code: u8 = 0;
        for (ids) |id| {
            if (worker_signal.load(.monotonic) != 0) break;
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            const job = (try self.startJob(allocator, id)) orelse continue;
            const results_path = try self.jobPath(allocator, id, "jsonl");
            var interruption: ?download.Interruption = null;
            const status = self.executeJob(allocator, tools, job, results_path, &interruption) catch |err| blk: {
                try self.stderr.print("Job #{d}: {s}\n", .{ id, @errorName(err) });
                break :blk 1;
            };
            const signal = worker_signal.load(.monotonic);
            try self.finishJob(allocator, id, status, if (signal == 0) interruption else null, results_path);
            if (interruption == null and status != 0 and exit_code == 0) exit_code = status;
        }
        const signal = worker_signal.load(.monotonic);
        if (signal != 0) return 128 + signal;
        return exit_code;
    }

    fn runnerLock(self: App) !fs.File {
        const runner = self.store.lockRunner() catch |err| return switch (err) {
            error.WouldBlock => self.report("A queue worker is already running", .{}),
            else => err,
        };
        errdefer runner.close();
        try self.drainWindowsWorker();
        return runner;
    }

    fn drainWindowsWorker(self: App) !void {
        if (builtin.os.tag == .windows) {
            const key = try self.store.directory.realpathAlloc(self.allocator, ".");
            defer self.allocator.free(key);
            const job = try windows.ProcessJob.init(self.allocator, key);
            job.close();
        }
    }

    fn pendingJobs(self: App, requested: ?[]const u64) ![]const u64 {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        var recovered = false;
        for (data.jobs.items) |*job| {
            if (job.status != .running) continue;
            try self.recoverJob(&data, job);
            recovered = true;
        }
        if (recovered) try self.store.save(data);

        if (requested) |ids| {
            for (ids) |id| {
                const index = indexOfId(state.Job, data.jobs.items, id) orelse
                    return self.report("Job #{d} does not exist", .{id});
                const job = data.jobs.items[index];
                if (job.status != .queued) return self.report("Job #{d} is {s}", .{ id, @tagName(job.status) });
            }
            return ids;
        }
        var ids: std.ArrayList(u64) = .empty;
        for (data.jobs.items) |job| {
            if (job.status == .queued) try ids.append(self.allocator, job.id);
        }
        return ids.items;
    }

    fn recoverJob(self: App, data: *state.State, job: *state.Job) !void {
        const results = try self.jobPath(self.allocator, job.id, "jsonl");
        try recordResults(self.allocator, data, job.id, results);
        job.status = if (job.interruption) |action| switch (action) {
            .pause => .paused,
            .cancel => .cancelled,
        } else .failed;
        job.interruption = null;
    }

    fn startJob(self: App, allocator: Allocator, id: u64) !?state.Job {
        const guard = try self.store.lock();
        defer guard.close();
        const data = try self.store.load(allocator);
        const index = indexOfId(state.Job, data.jobs.items, id) orelse return null;
        const job = &data.jobs.items[index];
        if (job.status != .queued) return null;
        job.attempt = try std.math.add(u64, job.attempt, 1);
        job.status = .running;
        try self.store.save(data);
        return job.*;
    }

    fn executeJob(self: App, allocator: Allocator, tools: download.Programs, job: state.Job, results_path: []const u8, interruption: *?download.Interruption) !u8 {
        const filename = try self.jobPath(allocator, job.id, "log");
        const log_file = try fs.createFileAbsolute(filename, .{ .truncate = false, .mode = 0o600 });
        defer log_file.close();
        try log_file.seekFromEnd(0);
        var log = log_file.writerStreaming(&.{});
        try log.interface.print("\nJob #{d}\n", .{job.id});

        return self.downloadJob(allocator, tools, job, results_path, &log.interface, interruption) catch |err| {
            try log.interface.print("allonsy: {s}\n", .{@errorName(err)});
            return err;
        };
    }

    const RunningJob = struct {
        store: state.Store,
        id: u64,
        attempt: u64,

        fn readInterruption(context: *const anyopaque) !?download.Interruption {
            if (worker_signal.load(.monotonic) != 0) return .cancel;
            const job: *const RunningJob = @ptrCast(@alignCast(context));
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const guard = try job.store.lock();
            defer guard.close();
            const data = try job.store.load(arena.allocator());
            const index = indexOfId(state.Job, data.jobs.items, job.id) orelse return error.JobNotFound;
            const current = data.jobs.items[index];
            if (current.status != .running or current.attempt != job.attempt) return error.InvalidAttempt;
            return current.interruption;
        }
    };

    fn downloadJob(self: App, allocator: Allocator, tools: download.Programs, job: state.Job, results_path: []const u8, log: *std.Io.Writer, interruption: *?download.Interruption) !u8 {
        const output = try paths.destination(allocator, self.home, job.options.output_dir);
        if (!eq(u8, output, "/")) try fs.cwd().makePath(output);
        const running = RunningJob{ .store = self.store, .id = job.id, .attempt = job.attempt };
        const capture: download.Capture = .{
            .log = log,
            .results_path = results_path,
            .stderr = self.stderr,
            .live = self.live_output,
            .control = .{ .context = &running, .read = RunningJob.readInterruption, .applied = interruption },
            .process_group_key = if (builtin.os.tag == .windows) try self.store.directory.realpathAlloc(allocator, ".") else "",
        };
        if (job.options.before_download) |hook| {
            try log.writeAll("[allonsy] Before download\n");
            const status = try self.runHook(allocator, hook, job.sources, capture);
            if (interruption.* != null) return 1;
            if (status != 0) return status;
        }
        const status = try download.run(allocator, self.env, tools, output, job.sources, job.options, self.stdout, capture);
        if (interruption.* != null) return status;
        if (status != 0) {
            if (job.options.on_failure) |hook| {
                try log.writeAll("[allonsy] After downloader failure\n");
                const hook_status = self.runHook(allocator, hook, job.sources, capture) catch |err| blk: {
                    try log.print("allonsy: failure hook: {s}\n", .{@errorName(err)});
                    break :blk 0;
                };
                if (hook_status != 0) try log.print("allonsy: failure hook exited with {d}\n", .{hook_status});
            }
            return status;
        }
        if (job.options.after_download) |hook| {
            try log.writeAll("[allonsy] After download\n");
            return self.runHook(allocator, hook, job.sources, capture);
        }
        return status;
    }

    fn runHook(self: App, allocator: Allocator, executable: []const u8, sources: []const []const u8, capture: download.Capture) !u8 {
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{executable}, sources });
        return download.runHook(allocator, self.env, argv, self.stdout, capture);
    }

    fn finishJob(self: App, allocator: Allocator, id: u64, status: u8, interruption: ?download.Interruption, results_path: []const u8) !void {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(allocator);
        const index = indexOfId(state.Job, data.jobs.items, id) orelse return error.JobNotFound;
        const job = &data.jobs.items[index];
        job.interruption = null;
        job.exit_code = if (status != 0 and interruption != null) null else status;
        job.status = if (status == 0) .complete else if (interruption) |action| switch (action) {
            .pause => .paused,
            .cancel => .cancelled,
        } else .failed;
        try recordResults(allocator, &data, id, results_path);
        try self.store.save(data);
        try self.removeJobFile(results_path);
    }

    fn removeJobFile(self: App, filename: []const u8) !void {
        fs.deleteFileAbsolute(filename) catch |err| switch (err) {
            error.FileNotFound => {},
            else => try self.stderr.print("Could not remove {s}: {s}\n", .{ filename, @errorName(err) }),
        };
    }

    fn jobPath(self: App, allocator: Allocator, id: u64, extension: []const u8) ![]const u8 {
        const name = try std.fmt.allocPrint(allocator, "job-{d}.{s}", .{ id, extension });
        return fs.path.join(allocator, &.{ self.store.path, name });
    }

    pub fn profile(self: App, command: cli.ProfileAction) !u8 {
        if (command == .list) {
            const data = try self.readState();
            for (data.profiles.items) |item| try self.stdout.print("{s}\n", .{item.name});
            return 0;
        }
        if (command == .show) {
            const data = try self.readState();
            const index = indexOfName(state.Profile, data.profiles.items, command.show) orelse
                return self.report("Profile '{s}' does not exist", .{command.show});
            try self.stdout.print("{f}\n", .{std.json.fmt(data.profiles.items[index].options, .{ .whitespace = .indent_2, .emit_null_optional_fields = false })});
            return 0;
        }
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        switch (command) {
            .list, .show => unreachable,
            .set => |request| {
                var options = request.options;
                if (options.output_dir) |dir| options.output_dir = try paths.absolute(self.allocator, self.home, dir);
                if (options.cookies_file) |file| options.cookies_file = try paths.absolute(self.allocator, self.home, file);
                if (options.before_download) |file| options.before_download = try paths.absolute(self.allocator, self.home, file);
                if (options.after_download) |file| options.after_download = try paths.absolute(self.allocator, self.home, file);
                if (options.on_failure) |file| options.on_failure = try paths.absolute(self.allocator, self.home, file);
                try download.validateOptions(options);
                if (!validProfileMatch(request)) return self.report("Use one hostname or an HTTPS or HTTP URL pattern with an exact hostname and optional * in the path", .{});
                if (profileConflict(data.profiles.items, request)) |conflict| {
                    return self.report("Automatic rule already matches profile '{s}'", .{conflict});
                }
                var item = request;
                item.options = options;
                if (indexOfName(state.Profile, data.profiles.items, item.name)) |index| {
                    data.profiles.items[index] = item;
                } else try data.profiles.append(self.allocator, item);
                try self.store.save(data);
            },
            .remove => |name| {
                const index = indexOfName(state.Profile, data.profiles.items, name) orelse
                    return self.report("Profile '{s}' does not exist", .{name});
                for (data.subscriptions.items) |entry| {
                    if (eq(u8, entry.profile orelse continue, name)) {
                        return self.report("Profile '{s}' is used by subscription '{s}'", .{ name, entry.name });
                    }
                }
                _ = data.profiles.orderedRemove(index);
                try self.store.save(data);
            },
        }
        return 0;
    }

    pub fn subscription(self: App, command: cli.SubscriptionAction) !u8 {
        if (command == .run) {
            const runner = try self.runnerLock();
            defer runner.close();
            const ids = try self.scheduleSubscriptions(command.run);
            return self.runJobs(runner, ids, null);
        }
        if (command == .reconcile) {
            const runner = try self.runnerLock();
            defer runner.close();
            const reconciliation = try self.enqueueReconciliation(command.reconcile);
            return self.runJobs(runner, &.{reconciliation.id}, reconciliation.programs);
        }
        if (command == .list) {
            const data = try self.readState();
            for (data.subscriptions.items) |item| {
                try self.stdout.print("{s}\tevery {d}h\t{s}{s}\n", .{ item.name, item.every_hours, item.source, if (item.enabled) "" else "\tpaused" });
            }
            return 0;
        }
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        switch (command) {
            .add => |request| {
                if (indexOfName(state.Subscription, data.subscriptions.items, request.name) != null) {
                    return self.report("Subscription '{s}' already exists", .{request.name});
                }
                if (request.profile) |name| {
                    if (indexOfName(state.Profile, data.profiles.items, name) == null) {
                        return self.report("Profile '{s}' does not exist", .{name});
                    }
                }
                try data.subscriptions.append(self.allocator, .{
                    .name = request.name,
                    .source = request.url,
                    .every_hours = request.every_hours,
                    .profile = request.profile,
                });
                try self.store.save(data);
            },
            .remove => |name| {
                const index = indexOfName(state.Subscription, data.subscriptions.items, name) orelse
                    return self.report("Subscription '{s}' does not exist", .{name});
                _ = data.subscriptions.orderedRemove(index);
                try self.store.save(data);
            },
            .active => |request| {
                const index = indexOfName(state.Subscription, data.subscriptions.items, request.name) orelse
                    return self.report("Subscription '{s}' does not exist", .{request.name});
                data.subscriptions.items[index].enabled = request.enabled;
                try self.store.save(data);
            },
            .list, .run, .reconcile => unreachable,
        }
        return 0;
    }

    fn enqueueReconciliation(self: App, name: []const u8) !struct { id: u64, programs: download.Programs } {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        const index = indexOfName(state.Subscription, data.subscriptions.items, name) orelse
            return self.report("Subscription '{s}' does not exist", .{name});
        const entry = data.subscriptions.items[index];
        if (!entry.enabled) return self.report("Enable checks for subscription '{s}' first", .{name});
        const sources = try self.allocator.dupe([]const u8, &.{entry.source});
        const options = try self.jobOptions(data, entry.profile, sources, .{ .playlist = true });
        const programs = try self.findPrograms();
        const id = try self.addJob(&data, sources, options);
        try self.store.save(data);
        return .{ .id = id, .programs = programs };
    }

    pub fn setAutomaticChecks(self: App, enabled: bool) !void {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        data.auto_check_subscriptions = enabled;
        try self.store.save(data);
    }

    fn scheduleSubscriptions(self: App, name: ?[]const u8) ![]const u64 {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        if (name) |selected| {
            const index = indexOfName(state.Subscription, data.subscriptions.items, selected) orelse
                return self.report("Subscription '{s}' does not exist", .{selected});
            if (!data.subscriptions.items[index].enabled)
                return self.report("Enable checks for subscription '{s}' first", .{selected});
        }
        const now = std.time.timestamp();
        var ids: std.ArrayList(u64) = .empty;
        var changed = false;
        for (data.jobs.items) |*job| {
            if (job.status != .running) continue;
            try self.recoverJob(&data, job);
            changed = true;
        }
        for (data.subscriptions.items) |*entry| {
            if (name) |selected| {
                if (!eq(u8, entry.name, selected)) continue;
            } else if (!entry.enabled) continue;

            const archive = try self.subscriptionArchive(entry.*);
            const previous = findSubscriptionJob(data.jobs.items, archive);
            if (previous) |job| {
                if (job.status == .paused) continue;
                if (job.status == .queued) {
                    try ids.append(self.allocator, job.id);
                    continue;
                }
            }
            if (name == null and entry.next_due > now) continue;

            const id = if (previous) |job| blk: {
                if (job.status == .complete or job.status == .cancelled) break :blk try self.addSubscriptionJob(&data, entry.*, archive);
                job.status = .queued;
                job.exit_code = null;
                break :blk job.id;
            } else try self.addSubscriptionJob(&data, entry.*, archive);
            try ids.append(self.allocator, id);
            entry.next_due = now + @as(i64, entry.every_hours) * std.time.s_per_hour;
            changed = true;
        }
        if (changed) try self.store.save(data);
        for (ids.items) |id| try self.stdout.print("Subscription job #{d}\n", .{id});
        return ids.items;
    }

    fn addSubscriptionJob(self: App, data: *state.State, entry: state.Subscription, archive: []const u8) !u64 {
        const sources = try self.allocator.dupe([]const u8, &.{entry.source});
        var options = try self.jobOptions(data.*, entry.profile, sources, .{ .playlist = true });
        options.archive = archive;
        return self.addJob(data, sources, options);
    }

    fn subscriptionArchive(self: App, entry: state.Subscription) ![]const u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(entry.name);
        hash.update(&.{0});
        hash.update(entry.source);
        const filename = try std.fmt.allocPrint(self.allocator, "archive-{s}.txt", .{std.fmt.bytesToHex(hash.finalResult(), .lower)});
        return fs.path.join(self.allocator, &.{ self.store.path, filename });
    }

    pub fn library(self: App, command: cli.LibraryAction) !u8 {
        switch (command) {
            .export_json => try writeJson(self.stdout, try self.libraryDocument()),
            .metrics => try writeJson(self.stdout, try self.libraryMetrics()),
            .metadata => |id| try writeJson(self.stdout, try self.libraryMetadata(id)),
            .search_subtitles => |query| try writeJson(self.stdout, try self.searchSubtitles(query, "")),
            .search_embedded_subtitles => |request| try writeJson(self.stdout, try self.searchEmbeddedSubtitles(request.query, request.language, request.file_query, null)),
            .bookmarks => |query| try writeJson(self.stdout, try self.searchBookmarks(query orelse "")),
            .list => |query| {
                const catalog = try self.libraryDocument();
                for (catalog.media) |item| {
                    if (query) |term| {
                        if (!matchesMedia(item, term)) continue;
                    }
                    try self.stdout.print("{d}\t{s}\n", .{ item.id, item.path });
                }
                return 0;
            },
            .import_file => |input| {
                const path = try paths.absolute(self.allocator, self.home, input);
                const info = try fs.cwd().statFile(path);
                if (info.kind != .file) return self.report("Choose an existing file", .{});
                const guard = try self.store.lock();
                defer guard.close();
                var data = try self.store.load(self.allocator);
                for (data.media.items) |item| {
                    if (eq(u8, item.path, path)) return 0;
                }
                const id = try data.allocateId();
                try data.media.append(self.allocator, .{ .id = id, .path = path, .bytes = info.size });
                try self.store.save(data);
                try self.stdout.print("Imported #{d}\n", .{id});
            },
            .favorite, .details => {
                const id = if (command == .favorite) command.favorite.id else command.details.id;
                const guard = try self.store.lock();
                defer guard.close();
                var data = try self.store.load(self.allocator);
                const index = indexOfId(state.Media, data.media.items, id) orelse
                    return self.report("Library item #{d} does not exist", .{id});
                if (command == .favorite) {
                    data.media.items[index].favorite = command.favorite.enabled;
                } else {
                    if (command.details.tags) |input| {
                        var tags: std.ArrayList([]const u8) = .empty;
                        var pieces = std.mem.splitScalar(u8, input, ',');
                        while (pieces.next()) |piece| {
                            const tag = std.mem.trim(u8, piece, " \t\r\n");
                            if (tag.len == 0 or containsTag(tags.items, tag)) continue;
                            if (tags.items.len == 20 or tag.len > 80) return self.report("Use up to 20 tags of at most 80 bytes", .{});
                            try tags.append(self.allocator, tag);
                        }
                        data.media.items[index].tags = tags.items;
                    }
                    if (command.details.notes) |input| {
                        if (input.len > 4096) return self.report("Use a note of at most 4,096 bytes", .{});
                        data.media.items[index].notes = if (input.len == 0) null else input;
                    }
                }
                try self.store.save(data);
            },
            .open, .reveal => |id| {
                const item = try self.mediaItem(id, false);
                if (builtin.os.tag == .windows) return windows.openPath(self.allocator, item.path, command == .reveal);
                if (builtin.os.tag == .macos) {
                    const args: []const []const u8 = if (command == .reveal)
                        &.{ "/usr/bin/open", "-R", item.path }
                    else
                        &.{ "/usr/bin/open", item.path };
                    return runProcess(self.allocator, self.env, args);
                }
                const target = if (command == .reveal) fs.path.dirname(item.path) orelse "/" else item.path;
                return runProcess(self.allocator, self.env, &.{ "xdg-open", target });
            },
            .forget => |id| _ = try self.mediaItem(id, true),
            .convert => |request| {
                const item = try self.mediaItem(request.id, false);
                const output = try paths.absolute(self.allocator, self.home, request.output);
                if (fs.cwd().statFile(output)) |_| {
                    return self.report("Choose a new output filename. The selected file already exists.", .{});
                } else |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                }
                const ffmpeg = try self.findFfmpeg(self.allocator, self.stderr);
                if (std.ascii.eqlIgnoreCase(fs.path.extension(output), ".mp4")) {
                    return download.convertMp4(self.allocator, self.env, self.bundled, ffmpeg, item.path, output) catch |err| switch (err) {
                        error.PathAlreadyExists => self.report("Choose a new output filename. The selected file already exists.", .{}),
                        error.ConversionOutputMissing => self.report("FFmpeg did not produce a converted file.", .{}),
                        error.ConversionPublishFailed => self.report("Could not safely save the converted file to the selected folder.", .{}),
                        else => err,
                    };
                }
                return runProcess(self.allocator, self.env, &.{ ffmpeg, "-nostdin", "-n", "-i", item.path, output });
            },
        }
        return 0;
    }

    pub fn libraryMetrics(self: App) !media_library.Metrics {
        const catalog = try self.libraryDocument();
        return media_library.measure(self.allocator, catalog.media);
    }

    fn subtitleLanguage(language: []const u8) ![]const u8 {
        const tag = std.mem.trim(u8, language, " \t\r\n");
        if (tag.len > 35) return error.InvalidSubtitleLanguage;
        return if (eq(u8, tag, "*")) "" else tag;
    }

    pub fn searchSubtitles(self: App, query: []const u8, language: []const u8) ![]media_library.SubtitleHit {
        const catalog = try self.libraryDocument();
        return media_library.searchSubtitles(self.allocator, catalog.media, query, try subtitleLanguage(language));
    }

    pub fn searchEmbeddedSubtitles(self: App, query: []const u8, language: []const u8, filter: []const u8, media_ids: ?[]const u64) !media_library.SubtitleSearch {
        const catalog = try self.libraryDocument();
        var selected: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer selected.deinit(self.allocator);
        if (media_ids) |ids| {
            for (ids) |id| try selected.put(self.allocator, id, {});
        }
        var filtered: std.ArrayList(state.Media) = .empty;
        const limited = filter.len != 0 or media_ids != null;
        if (limited) {
            for (catalog.media) |item| {
                if (media_ids != null and !selected.contains(item.id)) continue;
                if (filter.len == 0 or matchesMedia(item, filter)) try filtered.append(self.allocator, item);
            }
        }
        const files = if (limited) filtered.items else catalog.media;
        const tag = try subtitleLanguage(language);
        const sidecars = try media_library.searchSubtitles(self.allocator, files, query, tag);
        return media_library.searchEmbedded(self.allocator, self.env, self.bundled, self.stderr, self.store, files, sidecars, query, tag);
    }

    pub fn playbackDetails(self: App, id: u64) !playback.Entry {
        const guard = try self.store.lock();
        defer guard.close();
        const data = try self.store.load(self.allocator);
        const index = indexOfId(state.Media, data.media.items, id) orelse return error.UnknownLibraryItem;
        const file = data.media.items[index];
        const items = try playback.load(self.store, self.allocator);
        return if (playback.find(items.items, file)) |entry| entry.* else .{ .id = id, .path = file.path };
    }

    pub const PlaybackChange = union(enum) {
        position: u64,
        bookmark: struct { position_ms: u64, label: ?[]const u8 },
    };

    pub fn changePlayback(self: App, id: u64, change: PlaybackChange) !playback.Entry {
        const position = switch (change) {
            .position => |value| value,
            .bookmark => |value| value.position_ms,
        };
        if (position > playback.max_position_ms) return error.InvalidPlaybackPosition;
        const guard = try self.store.lock();
        defer guard.close();
        const data = try self.store.load(self.allocator);
        const index = indexOfId(state.Media, data.media.items, id) orelse return error.UnknownLibraryItem;
        const file = data.media.items[index];
        var items = try playback.load(self.store, self.allocator);
        var output: playback.Entry = .{ .id = id, .path = file.path };
        var existing: ?usize = null;
        for (items.items, 0..) |entry, entry_index| {
            if (entry.id != id) continue;
            existing = entry_index;
            if (eq(u8, entry.path, file.path)) output = entry;
            break;
        }
        switch (change) {
            .position => output.position_ms = position,
            .bookmark => |mark| try playback.changeBookmark(self.allocator, &output, position, mark.label),
        }
        if (existing) |entry_index| {
            if (output.position_ms == 0 and output.bookmarks.len == 0) {
                _ = items.swapRemove(entry_index);
            } else if (change == .position and items.items[entry_index].position_ms == position and
                eq(u8, items.items[entry_index].path, file.path))
            {
                return output;
            } else items.items[entry_index] = output;
        } else if (output.position_ms != 0 or output.bookmarks.len != 0) {
            try items.append(self.allocator, output);
        } else return output;
        try playback.save(self.store, items.items);
        return output;
    }

    pub fn searchBookmarks(self: App, query: []const u8) ![]playback.Hit {
        const data, const items = blk: {
            const guard = try self.store.lock();
            defer guard.close();
            break :blk .{ try self.store.load(self.allocator), try playback.load(self.store, self.allocator) };
        };
        // Only index files with bookmarks, even when the library is much larger.
        var catalog: std.AutoHashMapUnmanaged(u64, ?[]const u8) = .empty;
        defer catalog.deinit(self.allocator);
        for (items.items) |entry| {
            if (entry.bookmarks.len != 0) try catalog.put(self.allocator, entry.id, null);
        }
        if (catalog.count() == 0) return &.{};
        for (data.media.items) |item| {
            const path = catalog.getPtr(item.id) orelse continue;
            if (path.* == null) path.* = item.path;
        }
        var hits: std.ArrayList(playback.Hit) = .empty;
        for (items.items) |entry| {
            const path = catalog.get(entry.id) orelse null;
            if (!eq(u8, path orelse continue, entry.path)) continue;
            for (entry.bookmarks) |mark| {
                if (std.ascii.indexOfIgnoreCase(mark.label, query) == null) continue;
                try hits.append(self.allocator, .{ .id = entry.id, .position_ms = mark.position_ms, .label = mark.label });
            }
        }
        return hits.items;
    }

    pub fn libraryMetadata(self: App, id: u64) !std.json.Value {
        const item = try self.mediaItem(id, false);
        if (!fs.path.isAbsolute(item.path)) return error.MediaProbeFailed;
        const file = paths.openRegularFile(item.path) catch return error.MediaProbeFailed;
        defer file.close();
        const json = download.probeMedia(self.allocator, self.env, self.bundled, self.stderr, item.path, download.media_probe_timeout) catch return error.MediaProbeFailed;
        defer self.allocator.free(json);
        return std.json.parseFromSliceLeaky(std.json.Value, self.allocator, json, .{ .allocate = .alloc_always }) catch return error.MediaProbeFailed;
    }

    const FileDate = struct { id: u64, modified_at: i64 };

    pub fn libraryDates(self: App) ![]const FileDate {
        const catalog = try self.libraryDocument();
        var dates: std.ArrayList(FileDate) = .empty;
        errdefer dates.deinit(self.allocator);
        for (catalog.media) |item| {
            if (!fs.path.isAbsolute(item.path)) continue;
            const stat = fs.cwd().statFile(item.path) catch continue;
            if (stat.kind != .file) continue;
            const seconds = std.math.cast(i64, @divFloor(stat.mtime, std.time.ns_per_s)) orelse continue;
            try dates.append(self.allocator, .{ .id = item.id, .modified_at = seconds });
        }
        return dates.toOwnedSlice(self.allocator);
    }

    /// Read a snapshot without holding the state lock during output.
    pub fn readState(self: App) !state.State {
        const guard = try self.store.lock();
        defer guard.close();
        return self.store.load(self.allocator);
    }

    fn libraryDocument(self: App) !LibraryDocument {
        return .{ .media = (try self.readState()).media.items };
    }

    pub fn exportLibrary(self: App, destination: []const u8) !void {
        try self.saveJsonFile(destination, try self.libraryDocument());
    }

    const LibraryDocument = struct { version: u32 = 1, media: []state.Media };
    const BackupDocument = struct {
        version: u32 = 1,
        profiles: []state.Profile,
        subscriptions: []SavedSubscription,
        media: []state.Media,
        playback: ?[]playback.Entry = null,
    };
    const SavedSubscription = struct { subscription: state.Subscription, archive: ?[]const u8 = null };
    const PlaybackTarget = struct { original: []const u8, media_index: ?usize };
    const PlaybackTargets = std.AutoHashMapUnmanaged(u64, PlaybackTarget);

    const MovedRoot = struct {
        old: []const u8,
        new: []const u8,
        canonical_old: ?[]const u8,

        fn rebase(self: MovedRoot, allocator: Allocator, original: []const u8) !?[]const u8 {
            const windows_paths = !fs.path.isAbsolutePosix(self.old);
            if (windows_paths and !fs.path.isAbsoluteWindows(original)) return null;
            if (!windows_paths and !fs.path.isAbsolutePosix(original)) return null;
            const separators = if (windows_paths) "\\/" else "/";
            var prefix = std.mem.tokenizeAny(u8, self.old, separators);
            var suffix = std.mem.tokenizeAny(u8, original, separators);
            var matches = true;
            var prefix_end: usize = 0;
            while (prefix.next()) |part| {
                const current = suffix.next() orelse return null;
                prefix_end = @intFromPtr(current.ptr) - @intFromPtr(original.ptr) + current.len;
                matches = matches and (if (windows_paths) std.ascii.eqlIgnoreCase(part, current) else eq(u8, part, current));
            }
            if (!matches) {
                const canonical_old = self.canonical_old orelse return null;
                const candidate = original[0..prefix_end];
                // Windows may store a short path such as RUNNER~1 while the
                // user selects its long spelling. Plain path matching above
                // also works after the original folder has been relocated.
                if (candidate.len < 3 or !std.ascii.eqlIgnoreCase(self.old[0..2], candidate[0..2])) return null;
                const canonical = windowsLocalRealPath(allocator, candidate) orelse return null;
                defer allocator.free(canonical);
                if (!std.ascii.eqlIgnoreCase(canonical_old, canonical)) return null;
            }
            var components: std.ArrayList([]const u8) = .empty;
            defer components.deinit(allocator);
            try components.append(allocator, self.new);
            while (suffix.next()) |part| {
                if (eq(u8, part, ".") or eq(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidBackupMediaPath;
                if (builtin.os.tag == .windows and
                    (std.mem.indexOfAny(u8, part, "\\/:") != null or part[part.len - 1] == '.' or part[part.len - 1] == ' '))
                    return error.InvalidBackupMediaPath;
                try components.append(allocator, part);
            }
            if (components.items.len == 1) return error.InvalidBackupMediaPath;
            return try fs.path.join(allocator, components.items);
        }
    };

    fn windowsLocalRealPath(allocator: Allocator, path: []const u8) ?[]u8 {
        return if (builtin.os.tag == .windows) windows.longLocalPath(allocator, path) else null;
    }

    fn backupPathKey(allocator: Allocator, path: []const u8, moving: bool) ![]const u8 {
        if (moving and std.mem.indexOfScalar(u8, path, '~') != null) {
            if (windowsLocalRealPath(allocator, path)) |long| return long;
        }
        if (builtin.os.tag != .windows or std.mem.indexOfScalar(u8, path, '/') == null) return path;
        const normalized = try allocator.dupe(u8, path);
        std.mem.replaceScalar(u8, normalized, '/', '\\');
        return normalized;
    }

    pub fn backup(self: App, operation: cli.BackupAction) !u8 {
        switch (operation) {
            .save, .save_portable => |destination| {
                const runner = try self.runnerLock();
                defer runner.close();
                const lock = try self.store.lock();
                defer lock.close();
                const data = try self.store.load(self.allocator);
                const sources = try self.allocator.alloc(SavedSubscription, data.subscriptions.items.len);
                for (sources, data.subscriptions.items) |*saved, entry| {
                    saved.* = .{ .subscription = entry };
                    const archive = try self.subscriptionArchive(entry);
                    saved.archive = fs.cwd().readFileAlloc(self.allocator, archive, std.math.maxInt(usize)) catch |err| switch (err) {
                        error.FileNotFound => null,
                        else => return err,
                    };
                }
                if (operation == .save_portable) {
                    const items = try self.collectBackupPlayback(data.media.items);
                    try self.saveJsonFile(destination, .{
                        .version = @as(u32, 2),
                        .profiles = data.profiles.items,
                        .subscriptions = sources,
                        .media = data.media.items,
                        .playback = items,
                    });
                } else {
                    try self.saveJsonFile(destination, .{
                        .version = @as(u32, 1),
                        .profiles = data.profiles.items,
                        .subscriptions = sources,
                        .media = data.media.items,
                    });
                }
            },
            .restore => |filename| try self.restoreBackup(filename, null),
            .restore_moved => |request| try self.restoreMovedBackup(request.filename, request.old_root, request.new_root),
        }
        return 0;
    }

    fn collectBackupPlayback(self: App, media: []const state.Media) ![]playback.Entry {
        const entries = try playback.load(self.store, self.allocator);
        if (entries.items.len == 0) return &.{};
        var catalog: std.AutoHashMapUnmanaged(u64, ?[]const u8) = .empty;
        defer catalog.deinit(self.allocator);
        for (entries.items) |item| try catalog.put(self.allocator, item.id, null);
        for (media) |item| {
            if (catalog.getPtr(item.id)) |path| path.* = item.path;
        }
        var count: usize = 0;
        for (entries.items) |item| {
            const path = catalog.get(item.id).? orelse continue;
            if (!eq(u8, path, item.path)) continue;
            try playback.validate(item);
            entries.items[count] = item;
            count += 1;
        }
        return entries.items[0..count];
    }

    pub fn restoreMovedBackup(self: App, filename: []const u8, old: []const u8, new: []const u8) !void {
        if (!fs.path.isAbsolutePosix(old) and !fs.path.isAbsoluteWindows(old)) {
            return self.report("Enter the original absolute media folder from the backup.", .{});
        }
        try self.restoreBackup(filename, .{
            .old = old,
            .new = try paths.absolute(self.allocator, self.home, new),
            .canonical_old = windowsLocalRealPath(self.allocator, old),
        });
    }

    fn restoreBackup(self: App, filename: []const u8, move: ?MovedRoot) !void {
        const input_path = try paths.absolute(self.allocator, self.home, filename);
        const input = try fs.openFileAbsolute(input_path, .{});
        defer input.close();
        var buffer: [4096]u8 = undefined;
        var reader = input.reader(&buffer);
        var json = std.json.Reader.init(self.allocator, &reader.interface);
        defer json.deinit();
        const payload = try std.json.parseFromTokenSourceLeaky(BackupDocument, self.allocator, &json, .{});
        if (payload.version != 1 and payload.version != 2) return self.report("Unsupported backup version", .{});
        if ((payload.version == 2) != (payload.playback != null)) return error.InvalidBackupPlayback;

        const worker = try self.runnerLock();
        defer worker.close();
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        for (payload.profiles) |preset| {
            if (preset.name.len == 0 or indexOfName(state.Profile, data.profiles.items, preset.name) != null) continue;
            try download.validateOptions(preset.options);
            if (!validProfileMatch(preset)) return self.report("Backup has an invalid automatic profile rule", .{});
            if (profileConflict(data.profiles.items, preset) == null) {
                var incoming = preset;
                incoming.options.before_download = null;
                incoming.options.after_download = null;
                incoming.options.on_failure = null;
                try data.profiles.append(self.allocator, incoming);
            }
        }
        var target_paths: std.StringHashMapUnmanaged(usize) = .empty;
        defer target_paths.deinit(self.allocator);
        var playback_targets: PlaybackTargets = .empty;
        defer playback_targets.deinit(self.allocator);
        const has_playback = if (payload.playback) |entries| entries.len != 0 else false;
        var moved = false;
        for (data.media.items, 0..) |item, index| {
            const key = try backupPathKey(self.allocator, item.path, move != null);
            _ = try target_paths.getOrPutValue(self.allocator, key, index);
        }
        for (payload.media) |item| {
            var incoming = item;
            if (move) |roots| {
                if (try roots.rebase(self.allocator, item.path)) |new_path| {
                    incoming.path = new_path;
                    moved = true;
                }
            }
            var media_index: ?usize = null;
            if (fs.path.isAbsolute(incoming.path)) {
                const key = try backupPathKey(self.allocator, incoming.path, move != null);
                const target = try target_paths.getOrPut(self.allocator, key);
                if (!target.found_existing) {
                    incoming.id = try data.allocateId();
                    incoming.job_id = null;
                    try data.media.append(self.allocator, incoming);
                    target.value_ptr.* = data.media.items.len - 1;
                }
                media_index = target.value_ptr.*;
            }
            if (has_playback) {
                const target = try playback_targets.getOrPut(self.allocator, item.id);
                if (target.found_existing) return error.InvalidBackupPlayback;
                target.value_ptr.* = .{
                    .original = item.path,
                    .media_index = media_index,
                };
            }
        }
        if (move != null and !moved) return self.report("No library paths matched the original folder. Use the absolute folder shown in the backup.", .{});
        for (payload.subscriptions) |saved| {
            var entry = saved.subscription;
            if (entry.name.len == 0 or entry.source.len == 0 or entry.every_hours == 0 or
                indexOfName(state.Subscription, data.subscriptions.items, entry.name) != null) continue;
            if (entry.profile) |name| {
                if (indexOfName(state.Profile, data.profiles.items, name) == null) continue;
            }
            entry.enabled = false;
            try data.subscriptions.append(self.allocator, entry);
        }
        const restored_playback = if (payload.playback) |entries|
            try self.restoreBackupPlayback(entries, &playback_targets, data.media.items)
        else
            null;
        try self.store.save(data);
        // An interrupted restore can be retried. Playback references are added
        // only after the corresponding media entries have been published.
        if (restored_playback) |entries| try playback.save(self.store, entries);
        // Keep sources paused until the user enables them. With state saved first,
        // a failed archive write can be retried without leaving orphan archives.
        for (payload.subscriptions) |saved| {
            const contents = saved.archive orelse continue;
            const index = indexOfName(state.Subscription, data.subscriptions.items, saved.subscription.name) orelse continue;
            const entry = data.subscriptions.items[index];
            if (entry.enabled or !eq(u8, entry.source, saved.subscription.source)) continue;
            try self.restoreArchive(entry, contents);
        }
    }

    fn restoreBackupPlayback(
        self: App,
        incoming: []playback.Entry,
        targets: *PlaybackTargets,
        media_items: []const state.Media,
    ) !?[]playback.Entry {
        if (incoming.len == 0) return null;
        var local = try playback.load(self.store, self.allocator);
        var local_indices: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        defer local_indices.deinit(self.allocator);
        for (local.items, 0..) |item, index| try local_indices.put(self.allocator, item.id, index);
        var changed = false;
        for (incoming) |item| {
            try playback.validate(item);
            // Consume each ID once, including entries with no usable local path.
            const target = (targets.fetchRemove(item.id) orelse return error.InvalidBackupPlayback).value;
            if (!eq(u8, target.original, item.path)) return error.InvalidBackupPlayback;
            const media = media_items[target.media_index orelse continue];
            var remapped = item;
            remapped.id = media.id;
            remapped.path = media.path;
            const destination = try local_indices.getOrPut(self.allocator, media.id);
            if (!destination.found_existing) {
                destination.value_ptr.* = local.items.len;
                try local.append(self.allocator, remapped);
            } else {
                const local_entry = &local.items[destination.value_ptr.*];
                if (eq(u8, local_entry.path, media.path)) {
                    changed = (try playback.mergeBookmarks(self.allocator, local_entry, item.bookmarks)) or changed;
                    continue;
                }
                local_entry.* = remapped;
            }
            changed = true;
        }
        return if (changed) local.items else null;
    }

    fn restoreArchive(self: App, subscription_entry: state.Subscription, contents: []const u8) !void {
        const archive = try self.subscriptionArchive(subscription_entry);
        const filename = fs.path.basename(archive);
        if (self.store.directory.statFile(filename)) |_| {
            return;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        var buffer: [4096]u8 = undefined;
        var output = try self.store.directory.atomicFile(filename, .{ .mode = 0o600, .write_buffer = &buffer });
        defer output.deinit();
        try output.file_writer.interface.writeAll(contents);
        try output.flush();
        try output.file_writer.file.sync();
        try output.renameIntoPlace();
    }

    fn saveJsonFile(self: App, destination: []const u8, document: anytype) !void {
        const path = try paths.absolute(self.allocator, self.home, destination);
        const file = fs.createFileAbsolute(path, .{ .exclusive = true, .mode = 0o600 }) catch |err| switch (err) {
            error.PathAlreadyExists => return self.report("Choose a new output filename. The selected file already exists.", .{}),
            else => return err,
        };
        errdefer fs.deleteFileAbsolute(path) catch {};
        defer file.close();
        var buffer: [4096]u8 = undefined;
        var output = file.writerStreaming(&buffer);
        try writeJson(&output.interface, document);
        try output.interface.flush();
        try file.sync();
    }

    pub fn mediaItem(self: App, id: u64, forget: bool) !state.Media {
        const guard = try self.store.lock();
        defer guard.close();
        var data = try self.store.load(self.allocator);
        const index = indexOfId(state.Media, data.media.items, id) orelse
            return self.report("Library item #{d} does not exist", .{id});
        const item = data.media.items[index];
        if (forget) {
            _ = data.media.orderedRemove(index);
            try self.store.save(data);
        }
        return item;
    }

    fn report(self: App, comptime fmt: []const u8, args: anytype) error{ Reported, WriteFailed } {
        self.stderr.print("allonsy: " ++ fmt ++ "\n", args) catch return error.WriteFailed;
        return error.Reported;
    }
};

fn writeJson(output: *std.Io.Writer, document: anytype) !void {
    try std.json.Stringify.value(document, .{ .whitespace = .indent_2 }, output);
    try output.writeByte('\n');
}

fn matchesMedia(item: state.Media, term: []const u8) bool {
    if (std.ascii.indexOfIgnoreCase(item.path, term) != null) return true;
    if (std.ascii.indexOfIgnoreCase(item.notes orelse "", term) != null) return true;
    for (item.tags) |tag| {
        if (std.ascii.indexOfIgnoreCase(tag, term) != null) return true;
    }
    return false;
}

fn validMatchHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 253) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |character| {
            if (!std.ascii.isAlphanumeric(character) and character != '-') return false;
        }
    }
    return true;
}

fn httpUri(value: []const u8) ?std.Uri {
    const uri = std.Uri.parse(value) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    return uri;
}

fn uriPath(uri: std.Uri) []const u8 {
    return switch (uri.path) {
        .raw, .percent_encoded => |value| if (value.len == 0) "/" else value,
    };
}

fn validProfileMatch(preset: state.Profile) bool {
    if (preset.match_host) |host| return preset.match_url == null and validMatchHost(host);
    const uri = httpUri(preset.match_url orelse return true) orelse return false;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return false;
    var buffer: [253]u8 = undefined;
    return validMatchHost(uri.getHost(&buffer) catch return false);
}

fn profileConflict(profiles: []const state.Profile, preset: state.Profile) ?[]const u8 {
    for (profiles) |existing| {
        if (eq(u8, preset.name, existing.name)) continue;
        if (preset.match_host) |host| {
            if (std.ascii.eqlIgnoreCase(host, existing.match_host orelse continue)) return existing.name;
        }
        if (preset.match_url) |url| {
            if (eq(u8, url, existing.match_url orelse continue)) return existing.name;
        }
    }
    return null;
}

fn sourceMatchesProfile(source: []const u8, preset: state.Profile) bool {
    if (download.isVideoId(source)) return std.ascii.eqlIgnoreCase(preset.match_host orelse return false, "youtu.be");
    const uri = httpUri(source) orelse return false;
    var buffer: [253]u8 = undefined;
    const host = uri.getHost(&buffer) catch return false;
    if (preset.match_host) |name| return std.ascii.eqlIgnoreCase(name, host);
    const pattern = httpUri(preset.match_url orelse return false) orelse return false;
    var pattern_buffer: [253]u8 = undefined;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, pattern.scheme) or uri.port != pattern.port or
        !std.ascii.eqlIgnoreCase(host, pattern.getHost(&pattern_buffer) catch return false)) return false;
    const path = uriPath(uri);
    if (std.mem.indexOfScalar(u8, path, '\\') != null or
        std.ascii.indexOfIgnoreCase(path, "%2f") != null or std.ascii.indexOfIgnoreCase(path, "%5c") != null) return false;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        for ([_][]const u8{ ".", "..", "%2e", ".%2e", "%2e.", "%2e%2e" }) |dot_segment| {
            if (std.ascii.eqlIgnoreCase(component, dot_segment)) return false;
        }
    }
    return matchesPathPattern(path, uriPath(pattern));
}

fn matchesPathPattern(path: []const u8, pattern: []const u8) bool {
    var pieces = std.mem.splitScalar(u8, pattern, '*');
    const prefix = pieces.next() orelse unreachable;
    if (pieces.peek() == null) return eq(u8, path, prefix);
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    var remaining = path[prefix.len..];
    while (pieces.next()) |piece| {
        if (pieces.peek() == null) return std.mem.endsWith(u8, remaining, piece);
        const found = std.mem.indexOf(u8, remaining, piece) orelse return false;
        remaining = remaining[found + piece.len ..];
    }
    return false;
}

fn containsTag(tags: []const []const u8, term: []const u8) bool {
    for (tags) |tag| {
        if (std.ascii.eqlIgnoreCase(tag, term)) return true;
    }
    return false;
}

fn recordResults(allocator: Allocator, data: *state.State, id: u64, results_path: []const u8) !void {
    const file = fs.openFileAbsolute(results_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close();
    // A path byte can expand to six bytes when JSON-escaped.
    var buffer: [6 * fs.max_path_bytes + 4]u8 = undefined;
    var reader = file.readerStreaming(&buffer);
    var known: std.StringHashMapUnmanaged(usize) = .empty;
    defer known.deinit(allocator);
    for (data.media.items, 0..) |media, index| try known.put(allocator, media.path, index);
    while (try reader.interface.takeDelimiter('\n')) |line| {
        const item = std.json.parseFromSliceLeaky([]const u8, allocator, line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (!fs.path.isAbsolute(item)) continue;
        if (known.get(item)) |index| {
            if (data.media.items[index].job_id == null) data.media.items[index].job_id = id;
            continue;
        }
        const stat = fs.cwd().statFile(item) catch continue;
        if (stat.kind != .file) continue;
        const media_id = try data.allocateId();
        try data.media.append(allocator, .{ .id = media_id, .path = item, .job_id = id, .bytes = stat.size });
        try known.put(allocator, item, data.media.items.len - 1);
    }
}

fn indexOfId(comptime T: type, entries: []const T, id: u64) ?usize {
    for (entries, 0..) |entry, i| if (entry.id == id) return i;
    return null;
}

fn indexOfName(comptime T: type, entries: []const T, name: []const u8) ?usize {
    for (entries, 0..) |entry, i| if (eq(u8, entry.name, name)) return i;
    return null;
}

fn findSubscriptionJob(jobs: []state.Job, archive: []const u8) ?*state.Job {
    var i = jobs.len;
    while (i > 0) {
        i -= 1;
        const job = &jobs[i];
        if (eq(u8, job.options.archive orelse continue, archive)) return job;
    }
    return null;
}

fn mergeOptions(base: download.Options, overrides: download.Options) download.Options {
    return .{
        .output_dir = overrides.output_dir orelse base.output_dir,
        .format = overrides.format orelse base.format,
        .container = overrides.container orelse base.container,
        .audio_format = overrides.audio_format orelse base.audio_format,
        .playlist = overrides.playlist or base.playlist,
        .playlist_items = overrides.playlist_items orelse base.playlist_items,
        .subtitle_languages = overrides.subtitle_languages orelse base.subtitle_languages,
        .auto_subs = overrides.auto_subs or base.auto_subs,
        .thumbnail = overrides.thumbnail or base.thumbnail,
        .info_json = overrides.info_json or base.info_json,
        .section = if (overrides.sections.len != 0) null else overrides.section orelse base.section,
        .sections = if (overrides.sections.len != 0 or overrides.section != null) overrides.sections else base.sections,
        .rate_limit = overrides.rate_limit orelse base.rate_limit,
        .filename = overrides.filename orelse base.filename,
        .cookies_file = if (overrides.cookies_browser != null) overrides.cookies_file else overrides.cookies_file orelse base.cookies_file,
        .cookies_browser = if (overrides.cookies_file != null) overrides.cookies_browser else overrides.cookies_browser orelse base.cookies_browser,
        .headers = if (overrides.headers.len != 0) overrides.headers else base.headers,
        .extractor_args = overrides.extractor_args orelse base.extractor_args,
        .postprocessor_args = overrides.postprocessor_args orelse base.postprocessor_args,
        .before_download = overrides.before_download orelse base.before_download,
        .after_download = overrides.after_download orelse base.after_download,
        .on_failure = overrides.on_failure orelse base.on_failure,
    };
}

pub fn runProcess(allocator: Allocator, env: *const std.process.EnvMap, args: []const []const u8) !u8 {
    var child = std.process.Child.init(args, allocator);
    child.env_map = env;
    if (builtin.os.tag == .windows) child.create_no_window = true;
    return switch (try child.spawnAndWait()) {
        .Exited => |status| status,
        .Signal => |signal| @intCast(@min(128 + signal, 255)),
        else => 1,
    };
}

test "partial failure records playable results and retry keeps one library entry" {
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const home = try fixture.dir.realpathAlloc(allocator, ".");
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_STATE_HOME", home);
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();
    var app = try App.init(allocator, &env, home, &stdout.writer, &stderr.writer);
    defer app.store.close();

    const stub = try fixture.dir.createFile("yt-dlp", .{ .mode = 0o700 });
    try stub.writeAll(
        \\#!/bin/sh
        \\while [ "$#" -gt 2 ] && [ "$1" != --print-to-file ]; do shift; done
        \\[ "$1" = --print-to-file ] || exit 90
        \\results=$3
        \\while [ "$#" -gt 1 ] && [ "$1" != -- ]; do shift; done
        \\[ "$2" = https://youtu.be/hHAziowW_Vg ] || exit 91
        \\media="$HOME/Movies/Fake clip.mkv"
        \\printf 'fixture' > "$media" || exit 92
        \\printf '"%s"\n' "$media" >> "$results" || exit 93
        \\printf 'fixture failure\n' >&2
        \\exit 7
        \\
    );
    stub.close();
    const tools: download.Programs = .{
        .yt_dlp = try fs.path.join(allocator, &.{ home, "yt-dlp" }),
        .ffmpeg = "/unused/ffmpeg",
        .deno = "/unused/deno",
    };

    const id = try app.enqueue(.{ .sources = &.{"hHAziowW_Vg"}, .options = .{}, .profile = null });
    const results = try app.jobPath(allocator, id, "jsonl");
    for (0..2) |attempt| {
        if (attempt > 0) try std.testing.expectEqual(@as(u8, 0), try app.queue(.{ .retry = id }));
        const job = (try app.startJob(allocator, id)).?;
        var interruption: ?download.Interruption = null;
        const status = try app.executeJob(allocator, tools, job, results, &interruption);
        try std.testing.expectEqual(@as(u8, 7), status);
        try app.finishJob(allocator, id, status, interruption, results);

        const guard = try app.store.lock();
        defer guard.close();
        const data = try app.store.load(allocator);
        try std.testing.expectEqual(state.Status.failed, data.jobs.items[0].status);
        try std.testing.expectEqual(@as(?u8, 7), data.jobs.items[0].exit_code);
        try std.testing.expectEqual(@as(usize, 1), data.media.items.len);
        try std.testing.expectEqual(@as(?u64, id), data.media.items[0].job_id);
        try std.testing.expectEqualStrings("Fake clip.mkv", fs.path.basename(data.media.items[0].path));
    }
    try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "fixture failure") != null);
}
