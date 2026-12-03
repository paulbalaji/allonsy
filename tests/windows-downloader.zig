const std = @import("std");

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const arguments = try std.process.argsAlloc(allocator);
    const home = try std.process.getEnvVarOwned(allocator, "HOME");
    if (std.mem.eql(u8, arguments[arguments.len - 1], "fixture-child")) {
        try ready(allocator, home, "child");
        std.Thread.sleep(60 * std.time.ns_per_s);
        return;
    }
    var child = std.process.Child.init(&.{ arguments[0], "fixture-child" }, allocator);
    child.create_no_window = true;
    try child.spawn();
    try ready(allocator, home, "downloader");
    _ = try child.wait();
}

fn ready(allocator: std.mem.Allocator, home: []const u8, name: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ home, name });
    const id = try std.fmt.allocPrint(allocator, "{d}", .{GetCurrentProcessId()});
    const file = try std.fs.createFileAbsolute(path, .{});
    defer file.close();
    try file.writeAll(id);
}
