const std = @import("std");
const builtin = @import("builtin");
const download = @import("download.zig");

const schema_version = 1;
const state_file = "state.json";
const state_lock = "state.lock";
const runner_lock = "runner.lock";

pub const Status = enum { queued, running, complete, failed, paused, cancelled };

pub const Job = struct {
    id: u64,
    sources: []const []const u8,
    options: download.Options,
    status: Status = .queued,
    exit_code: ?u8 = null,
    attempt: u64 = 0,
    interruption: ?download.Interruption = null,
};

pub const Profile = struct {
    name: []const u8,
    options: download.Options,
    match_host: ?[]const u8 = null,
    match_url: ?[]const u8 = null,
};

pub const Subscription = struct {
    name: []const u8,
    source: []const u8,
    every_hours: u32 = 24,
    profile: ?[]const u8 = null,
    next_due: i64 = 0,
    enabled: bool = true,
};

pub const Media = struct {
    id: u64,
    path: []const u8,
    job_id: ?u64 = null,
    favorite: bool = false,
    tags: []const []const u8 = &.{},
    notes: ?[]const u8 = null,
    bytes: ?u64 = null,
};

pub const State = struct {
    next_id: u64 = 1,
    jobs: std.ArrayListUnmanaged(Job) = .empty,
    profiles: std.ArrayListUnmanaged(Profile) = .empty,
    subscriptions: std.ArrayListUnmanaged(Subscription) = .empty,
    auto_check_subscriptions: bool = false,
    media: std.ArrayListUnmanaged(Media) = .empty,

    pub fn allocateId(self: *State) !u64 {
        const id = self.next_id;
        self.next_id = std.math.add(u64, id, 1) catch return error.StateIdExhausted;
        return id;
    }
};

const Document = struct {
    version: u32,
    next_id: u64 = 1,
    jobs: []Job = &.{},
    profiles: []Profile = &.{},
    subscriptions: []Subscription = &.{},
    auto_check_subscriptions: bool = false,
    media: []Media = &.{},

    fn validate(self: Document) !void {
        if (self.version != schema_version) return error.UnsupportedStateVersion;
        if (self.next_id == 0) return error.InvalidStateId;
        for (self.jobs) |job| {
            if (job.id == 0 or job.id >= self.next_id) return error.InvalidStateId;
        }
        for (self.media) |item| {
            if (item.id == 0 or item.id >= self.next_id) return error.InvalidStateId;
        }
    }

    fn toState(self: Document) !State {
        try self.validate();
        return .{
            .next_id = self.next_id,
            .jobs = .fromOwnedSlice(self.jobs),
            .profiles = .fromOwnedSlice(self.profiles),
            .subscriptions = .fromOwnedSlice(self.subscriptions),
            .auto_check_subscriptions = self.auto_check_subscriptions,
            .media = .fromOwnedSlice(self.media),
        };
    }
};

pub const Store = struct {
    path: []const u8,
    directory: std.fs.Dir,

    pub fn open(allocator: std.mem.Allocator, env: *const std.process.EnvMap, home: []const u8) !Store {
        const xdg_state_home = env.get("XDG_STATE_HOME") orelse "";
        const path = if (std.fs.path.isAbsolute(xdg_state_home))
            try std.fs.path.join(allocator, &.{ xdg_state_home, "allonsy" })
        else fallback: {
            if (!std.fs.path.isAbsolute(home)) return error.InvalidHome;
            if (builtin.os.tag == .windows) {
                const local = env.get("LOCALAPPDATA") orelse try std.fs.path.join(allocator, &.{ home, "AppData", "Local" });
                break :fallback try std.fs.path.join(allocator, &.{ local, "Allonsy" });
            }
            break :fallback try std.fs.path.join(allocator, &.{ home, ".local", "state", "allonsy" });
        };
        errdefer allocator.free(path);

        try std.fs.cwd().makePath(std.fs.path.dirname(path).?);
        (if (builtin.os.tag == .windows) std.fs.cwd().makeDir(path) else std.posix.mkdir(path, 0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        // Request a readable directory descriptor so it can be synced on Linux.
        return .{ .path = path, .directory = try std.fs.openDirAbsolute(path, .{ .iterate = true }) };
    }

    pub fn close(self: *Store) void {
        self.directory.close();
    }

    /// Use one lock for the entire load, mutation, and save. Closing the file unlocks it.
    pub fn lock(self: Store) !std.fs.File {
        return self.directory.createFile(state_lock, .{
            .truncate = false,
            .lock = .exclusive,
            .mode = 0o600,
        });
    }

    /// Serialize queue runners without blocking state transactions during downloads.
    pub fn lockRunner(self: Store) !std.fs.File {
        return self.directory.createFile(runner_lock, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .mode = 0o600,
        });
    }

    /// The caller owns the state lock and the arena that backs the returned state.
    pub fn load(self: Store, arena: std.mem.Allocator) !State {
        const document = try self.loadDocument(arena, state_file, Document) orelse return .{};
        return document.toState();
    }

    /// Parsed strings may borrow the input bytes from the caller's arena.
    pub fn loadDocument(self: Store, arena: std.mem.Allocator, filename: []const u8, comptime T: type) !?T {
        const file = self.directory.openFile(filename, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close();

        // Borrow only when the entire document fits within the JSON token limit.
        // Larger files must stream so the scanner enforces the limit per value.
        const size = try file.getEndPos();
        if (size <= std.json.default_max_value_len) {
            const bytes = try arena.alloc(u8, @intCast(size));
            var input = file.reader(&.{});
            try input.interface.readSliceAll(bytes);
            return try std.json.parseFromSliceLeaky(T, arena, bytes, .{});
        }
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(&buffer);
        var json = std.json.Reader.init(arena, &reader.interface);
        defer json.deinit();
        return try std.json.parseFromTokenSourceLeaky(T, arena, &json, .{});
    }

    /// Publish a complete state snapshot while holding the state lock.
    pub fn save(self: Store, state: State) !void {
        const document: Document = .{
            .version = schema_version,
            .next_id = state.next_id,
            .jobs = state.jobs.items,
            .profiles = state.profiles.items,
            .subscriptions = state.subscriptions.items,
            .auto_check_subscriptions = state.auto_check_subscriptions,
            .media = state.media.items,
        };
        try document.validate();
        try self.saveDocument(state_file, document);
    }

    /// Write an atomic document while holding the state lock.
    pub fn saveDocument(self: Store, filename: []const u8, document: anytype) !void {
        var buffer: [4096]u8 = undefined;
        var output = try self.directory.atomicFile(filename, .{ .mode = 0o600, .write_buffer = &buffer });
        defer output.deinit();
        // Optional fields in the private state documents default to null.
        try std.json.Stringify.value(document, .{ .emit_null_optional_fields = false }, &output.file_writer.interface);
        try output.file_writer.interface.writeByte('\n');
        try output.flush();
        try output.file_writer.file.sync();
        try output.renameIntoPlace();
        if (builtin.os.tag == .windows) return;
        switch (std.posix.errno(std.c.fsync(self.directory.fd))) {
            .SUCCESS, .INVAL, .OPNOTSUPP => {},
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
};

test "open uses absolute XDG state home or the home fallback with private permissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realpathAlloc(allocator, ".");
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();

    try env.put("XDG_STATE_HOME", "relative/path");
    var fallback = try Store.open(allocator, &env, root);
    defer fallback.close();
    try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ root, ".local/state/allonsy" }), fallback.path);
    try std.testing.expectEqual(@as(std.fs.File.Mode, 0), (try fallback.directory.stat()).mode & 0o077);

    const state_home = try std.fs.path.join(allocator, &.{ root, "custom-state" });
    try env.put("XDG_STATE_HOME", state_home);
    var custom = try Store.open(allocator, &env, root);
    defer custom.close();
    try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ state_home, "allonsy" }), custom.path);
}

test "state round trips all collections and advances identifiers across writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realpathAlloc(allocator, ".");
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    var store = try Store.open(allocator, &env, root);
    defer store.close();
    const file_lock = try store.lock();
    defer file_lock.close();

    var state = try store.load(allocator);
    try std.testing.expectEqual(@as(usize, 0), state.jobs.items.len);
    const job_id = try state.allocateId();
    try state.jobs.append(allocator, .{ .id = job_id, .sources = &.{"hHAziowW_Vg"}, .options = .{} });
    try state.profiles.append(allocator, .{ .name = "music", .options = .{} });
    try state.subscriptions.append(allocator, .{ .name = "weeklies", .source = "https://example.com/feed", .profile = "music" });
    const media_id = try state.allocateId();
    try state.media.append(allocator, .{ .id = media_id, .path = "/tmp/a video.mkv", .job_id = job_id });
    try store.save(state);

    var reloaded = try store.load(allocator);
    try std.testing.expectEqual(@as(u64, 3), reloaded.next_id);
    try std.testing.expectEqualDeep(state.jobs.items, reloaded.jobs.items);
    try std.testing.expectEqualDeep(state.profiles.items, reloaded.profiles.items);
    try std.testing.expectEqualDeep(state.subscriptions.items, reloaded.subscriptions.items);
    try std.testing.expectEqualDeep(state.media.items, reloaded.media.items);

    reloaded.jobs.items[0].status = .complete;
    reloaded.jobs.items[0].exit_code = 0;
    try store.save(reloaded);
    const final = try store.load(allocator);
    try std.testing.expectEqual(Status.complete, final.jobs.items[0].status);
    try std.testing.expectEqual(@as(?u8, 0), final.jobs.items[0].exit_code);
    try std.testing.expectEqual(@as(std.fs.File.Mode, 0), (try store.directory.statFile(state_file)).mode & 0o077);
}

test "unknown versions and invalid identifiers fail without rewriting state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realpathAlloc(allocator, ".");
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    var store = try Store.open(allocator, &env, root);
    defer store.close();
    const file_lock = try store.lock();
    defer file_lock.close();

    try store.directory.writeFile(.{ .sub_path = state_file, .data = "{\"version\":9000}" });
    try std.testing.expectError(error.UnsupportedStateVersion, store.load(allocator));
    try std.testing.expectEqualStrings("{\"version\":9000}", try store.directory.readFileAlloc(allocator, state_file, 4096));

    try store.directory.writeFile(.{ .sub_path = state_file, .data = "{\"version\":1,\"next_id\":0}" });
    try std.testing.expectError(error.InvalidStateId, store.load(allocator));
    var at_limit: State = .{ .next_id = std.math.maxInt(u64) };
    try std.testing.expectError(error.StateIdExhausted, at_limit.allocateId());
}

test "large documents still enforce the JSON limit per string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    const store = Store{ .path = ".", .directory = temporary.dir };
    const guard = try store.lock();
    defer guard.close();

    const notes = try allocator.alloc(u8, std.json.default_max_value_len + 1);
    @memset(notes, 'x');
    var data: State = .{ .next_id = 2 };
    try data.media.append(allocator, .{ .id = 1, .path = "video.mkv", .notes = notes[1..] });
    try store.save(data);
    const loaded = try store.load(allocator);
    try std.testing.expectEqualStrings(notes[1..], loaded.media.items[0].notes.?);

    data.media.items[0].notes = notes;
    try store.save(data);
    try std.testing.expectError(error.ValueTooLong, store.load(allocator));
}

test "runner and state locks serialize independently and release on close" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realpathAlloc(allocator, ".");
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    var store = try Store.open(allocator, &env, root);
    defer store.close();
    var contender = try Store.open(allocator, &env, root);
    defer contender.close();

    {
        const runner = try store.lockRunner();
        defer runner.close();
        try std.testing.expectError(error.WouldBlock, contender.lockRunner());
        const the_lock = try contender.lock();
        defer the_lock.close();
        const try_state = try store.directory.openFile(state_lock, .{});
        defer try_state.close();
        try std.testing.expect(!try try_state.tryLock(.exclusive));
    }
    const runner = try contender.lockRunner();
    defer runner.close();
}
