const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const path = std.fs.path;

pub fn openRegularFile(absolute_path: []const u8) !std.fs.File {
    const file = if (builtin.os.tag == .windows)
        try std.fs.openFileAbsolute(absolute_path, .{})
    else
        std.fs.File{ .handle = try std.posix.open(absolute_path, .{ .NONBLOCK = true, .CLOEXEC = true }, 0) };
    errdefer file.close();
    if ((try file.stat()).kind != .file) return error.NotRegularFile;
    return file;
}

pub fn homeDirectory(allocator: Allocator, env: *const std.process.EnvMap) ![]const u8 {
    if (env.get("HOME")) |home| return home;
    if (builtin.os.tag == .windows) return env.get("USERPROFILE") orelse error.HomeNotFound;
    const account = std.c.getpwuid(std.posix.getuid()) orelse return error.HomeNotFound;
    return allocator.dupe(u8, std.mem.span(account.dir orelse return error.HomeNotFound));
}

pub fn destination(allocator: Allocator, home: []const u8, requested: ?[]const u8) ![]const u8 {
    const output = requested orelse try path.join(allocator, &.{ home, if (builtin.os.tag == .windows) "Videos" else "Movies" });
    return absolute(allocator, home, output);
}

pub fn absolute(allocator: Allocator, home: []const u8, requested: []const u8) ![]const u8 {
    const expanded = try expandHome(allocator, home, requested);
    if (builtin.os.tag == .windows) {
        const cwd = try std.process.getCwdAlloc(allocator);
        defer allocator.free(cwd);
        return path.resolve(allocator, &.{ cwd, expanded });
    }
    const base = if (path.isAbsolute(expanded)) "/" else try std.process.getCwdAlloc(allocator);
    return resolve(allocator, base, expanded, 0);
}

fn expandHome(allocator: Allocator, home: []const u8, requested: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, requested, "~")) return requested;
    const slash = std.mem.indexOfAny(u8, requested, if (builtin.os.tag == .windows) "/\\" else "/") orelse requested.len;
    const user = requested[1..slash];
    const directory = if (user.len == 0) home else blk: {
        if (builtin.os.tag == .windows) return error.UnknownUser;
        const username = try allocator.dupeZ(u8, user);
        const account = std.c.getpwnam(username) orelse return error.UnknownUser;
        break :blk std.mem.span(account.dir orelse return error.HomeNotFound);
    };
    const rest = if (slash == requested.len) "" else requested[slash + 1 ..];
    return path.join(allocator, &.{ directory, rest });
}

// Resolve symlinks before processing the next component, including when the
// symlink target or final output directory does not yet exist.
fn resolve(allocator: Allocator, base: []const u8, input: []const u8, depth: u8) ![]const u8 {
    if (depth == 40) return error.SymLinkLoop;
    var current = if (path.isAbsolute(input)) "/" else base;
    var components = std.mem.tokenizeScalar(u8, input, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            current = path.dirname(current) orelse "/";
            continue;
        }
        const joined = try path.join(allocator, &.{ current, component });
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const target = std.fs.readLinkAbsolute(joined, &buffer) catch |err| switch (err) {
            error.NotLink, error.FileNotFound, error.NotDir => {
                current = joined;
                continue;
            },
            else => return err,
        };
        current = try resolve(allocator, current, target, depth + 1);
    }
    return current;
}

test "resolve destination through a symlink before applying .." {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink("one/two", "alias", .{ .is_directory = true });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const base = try tmp.dir.realpathAlloc(allocator, ".");
    const expected = try path.join(allocator, &.{ base, "one", "Movies" });
    try std.testing.expectEqualStrings(expected, try destination(allocator, base, "~/alias/../Movies"));
}
