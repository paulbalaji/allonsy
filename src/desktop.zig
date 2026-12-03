const std = @import("std");
const download = @import("download.zig");
const paths = @import("paths.zig");
const state = @import("state.zig");
const App = @import("workflow.zig").App;

const Request = struct {
    op: enum {
        snapshot,
        inspect,
        enqueue,
        run,
        retry,
        remove,
        log,
        open,
        reveal,
        profile_save,
        profile_remove,
        subscription_add,
        subscription_remove,
        subscription_run,
    },
    id: ?u64 = null,
    source: ?[]const u8 = null,
    name: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    every_hours: u32 = 24,
    options: download.Options = .{},
    disable_audio_extraction: bool = false,
};

const Format = struct {
    format_id: []const u8,
    ext: ?[]const u8 = null,
    resolution: ?[]const u8 = null,
    format_note: ?[]const u8 = null,
    vcodec: ?[]const u8 = null,
    acodec: ?[]const u8 = null,
    fps: ?f64 = null,
};

const MediaInfo = struct {
    title: ?[]const u8 = null,
    formats: []Format = &.{},
    entries: []const ?MediaInfo = &.{},
};

pub fn main() void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var stdout = std.fs.File.stdout().writerStreaming(&.{});
    var messages: std.Io.Writer.Allocating = .init(allocator);
    defer messages.deinit();
    run(allocator, &stdout.interface, &messages.writer) catch |err| {
        const details = std.mem.trim(u8, messages.written(), " \r\n\t");
        const message = if (details.len > 0 and std.unicode.utf8ValidateSlice(details)) details else switch (err) {
            error.MissingSource => "Enter a video URL or YouTube video ID.",
            error.MissingName => "Enter a name.",
            error.MissingId => "Select an item first.",
            error.InvalidInterval => "Enter an interval of at least one hour.",
            error.NoFormats => "No downloadable formats were found for this source.",
            error.JobFailed => "A job failed. Open its log for details.",
            error.OperationFailed => "The operation failed.",
            else => @errorName(err),
        };
        std.json.Stringify.value(.{ .ok = false, .message = message }, .{}, &stdout.interface) catch {};
    };
}

fn run(allocator: std.mem.Allocator, output: *std.Io.Writer, diagnostics: *std.Io.Writer) !void {
    var buffer: [4096]u8 = undefined;
    var input = std.fs.File.stdin().readerStreaming(&buffer);
    const body = try input.interface.allocRemaining(allocator, .limited(128 * 1024));
    var request = try std.json.parseFromSliceLeaky(Request, allocator, body, .{});
    request.options.archive = null;
    request.options.inspection = .none;

    const env = try std.process.getEnvMap(allocator);
    const home = try paths.homeDirectory(allocator, &env);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var app = try App.init(allocator, &env, home, &discard.writer, diagnostics);
    defer app.store.close();
    app.live_output = false;

    switch (request.op) {
        .snapshot => try snapshot(app, output),
        .inspect => try inspect(app, try required(request.source, error.MissingSource), output),
        .enqueue => {
            const id = try app.enqueue(.{
                .sources = &.{try required(request.source, error.MissingSource)},
                .options = request.options,
                .profile = request.profile,
                .disable_audio_extraction = request.disable_audio_extraction,
            });
            try respond(output, .{ .id = id });
        },
        .log => try respond(output, try readLog(app, request.id orelse return error.MissingId, 24 * 1024)),
        else => {
            try act(app, request);
            try respond(output, .{});
        },
    }
}

fn act(app: App, request: Request) !void {
    switch (request.op) {
        .run => if (try app.runQueue(request.id) != 0) return error.JobFailed,
        .retry => {
            const id = request.id orelse return error.MissingId;
            try checkStatus(try app.queue(.{ .retry = id }));
            if (try app.runQueue(id) != 0) return error.JobFailed;
        },
        .remove => try checkStatus(try app.queue(.{ .remove = request.id orelse return error.MissingId })),
        .open => try checkStatus(try app.library(.{ .open = request.id orelse return error.MissingId })),
        .reveal => try checkStatus(try app.library(.{ .reveal = request.id orelse return error.MissingId })),
        .profile_save => try checkStatus(try app.profile(.{ .set = .{
            .name = request.name orelse return error.MissingName,
            .options = request.options,
        } })),
        .profile_remove => try checkStatus(try app.profile(.{ .remove = request.name orelse return error.MissingName })),
        .subscription_add => {
            if (request.every_hours == 0) return error.InvalidInterval;
            try checkStatus(try app.subscription(.{ .add = .{
                .name = try required(request.name, error.MissingName),
                .url = try required(request.source, error.MissingSource),
                .every_hours = request.every_hours,
                .profile = request.profile,
            } }));
        },
        .subscription_remove => try checkStatus(try app.subscription(.{ .remove = request.name orelse return error.MissingName })),
        .subscription_run => if (try app.subscription(.{ .run = request.name }) != 0) return error.JobFailed,
        else => unreachable,
    }
}

fn required(value: ?[]const u8, missing: anyerror) ![]const u8 {
    const trimmed = std.mem.trim(u8, value orelse return missing, " \r\n\t");
    return if (trimmed.len == 0) missing else trimmed;
}

fn checkStatus(status: u8) !void {
    if (status != 0) return error.OperationFailed;
}

fn respond(output: *std.Io.Writer, data: anytype) !void {
    try std.json.Stringify.value(.{ .ok = true, .data = data }, .{ .emit_nonportable_numbers_as_strings = true }, output);
}

fn snapshot(app: App, output: *std.Io.Writer) !void {
    const data = read_state: {
        const lock = try app.store.lock();
        defer lock.close();
        break :read_state try app.store.load(app.allocator);
    };
    const worker_active = check_worker: {
        const runner = app.store.lockRunner() catch |err| switch (err) {
            error.WouldBlock => break :check_worker true,
            else => return err,
        };
        runner.close();
        break :check_worker false;
    };
    const JobView = struct { job: state.Job, progress: ?f64 };
    const jobs = try app.allocator.alloc(JobView, data.jobs.items.len);
    for (jobs, data.jobs.items) |*view, job| {
        view.* = .{
            .job = job,
            .progress = if (job.status == .running) findProgress(try readLog(app, job.id, 4096)) else null,
        };
    }
    try respond(output, .{
        .jobs = jobs,
        .profiles = data.profiles.items,
        .subscriptions = data.subscriptions.items,
        .media = data.media.items,
        .worker_active = worker_active,
        .home = try paths.absolute(app.allocator, app.home, app.home),
        .destination = try paths.destination(app.allocator, app.home, null),
    });
}

fn inspect(app: App, source: []const u8, output: *std.Io.Writer) !void {
    const programs = try download.findPrograms(app.allocator, app.env, app.home, app.stderr);
    const result = try download.inspectFormats(app.allocator, app.env, programs, source);
    switch (result.term) {
        .Exited => |code| if (code != 0) {
            try app.stderr.writeAll(result.stderr);
            return error.OperationFailed;
        },
        else => return error.OperationFailed,
    }
    const media = try std.json.parseFromSliceLeaky(MediaInfo, app.allocator, result.stdout, .{ .ignore_unknown_fields = true });
    const playable = playableMedia(media) orelse return error.NoFormats;
    try respond(output, .{ .title = playable.title, .formats = playable.formats });
}

fn playableMedia(media: MediaInfo) ?MediaInfo {
    var count: usize = 0;
    for (media.formats) |format| {
        if (std.mem.eql(u8, format.vcodec orelse "", "none") and std.mem.eql(u8, format.acodec orelse "", "none")) continue;
        media.formats[count] = format;
        count += 1;
    }
    if (count > 0) return .{ .title = media.title, .formats = media.formats[0..count] };
    for (media.entries) |entry| if (entry) |item| {
        if (playableMedia(item)) |playable| return playable;
    };
    return null;
}

fn readLog(app: App, id: u64, limit: usize) ![]const u8 {
    const name = try std.fmt.allocPrint(app.allocator, "job-{d}.log", .{id});
    const file = app.store.directory.openFile(name, .{}) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    defer file.close();
    const size = try file.getEndPos();
    const count: usize = @intCast(@min(size, limit));
    try file.seekTo(size - count);
    const bytes = try app.allocator.alloc(u8, count);
    const read = bytes[0..try file.readAll(bytes)];
    const valid_start = if (size > count) (std.mem.indexOfScalar(u8, read, '\n') orelse return "") + 1 else 0;
    return if (std.unicode.utf8ValidateSlice(read[valid_start..])) read[valid_start..] else "";
}

fn findProgress(log: []const u8) ?f64 {
    var lines = std.mem.splitBackwardsScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Job #")) return null;
        const prefix = "[download] ";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const payload = std.mem.trimStart(u8, line[prefix.len..], " ");
        const end = std.mem.indexOfScalar(u8, payload, '%') orelse continue;
        const value = std.fmt.parseFloat(f64, payload[0..end]) catch continue;
        if (value >= 0 and value <= 100) return value;
    }
    return null;
}

test "progress uses the current attempt and ignores unrelated lines" {
    try std.testing.expectEqual(@as(?f64, 42.5), findProgress("Job #3\n[download]  42.5% of 10 MiB\n[download] Destination: test%file.mkv\n"));
    try std.testing.expectEqual(@as(?f64, null), findProgress("[download] 100% of 10 MiB\n\nJob #3\n"));
}

test "format inspection skips storyboards and retains media with unknown codecs" {
    const parsed = try std.json.parseFromSlice(MediaInfo, std.testing.allocator,
        \\{"entries":[null,
        \\  {"formats":[{"format_id":"sb1","vcodec":"none","acodec":"none"}]},
        \\  {"title":"Clip","formats":[{"format_id":"sb0","vcodec":"none","acodec":"none"},
        \\  {"format_id":"137","vcodec":"avc1","acodec":"none"},{"format_id":"source"}]}]}
    , .{});
    defer parsed.deinit();
    const media = playableMedia(parsed.value).?;
    try std.testing.expectEqualStrings("Clip", media.title.?);
    try std.testing.expectEqual(@as(usize, 2), media.formats.len);
    try std.testing.expectEqualStrings("137", media.formats[0].format_id);
    try std.testing.expectEqualStrings("source", media.formats[1].format_id);
}
