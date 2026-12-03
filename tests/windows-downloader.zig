const std = @import("std");

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(access: u32, inherit: i32, process_id: u32) callconv(.winapi) ?std.os.windows.HANDLE;

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const arguments = try std.process.argsAlloc(allocator);
    const home = try std.process.getEnvVarOwned(allocator, "HOME");
    if (std.mem.endsWith(u8, arguments[arguments.len - 1], "/after-crash")) {
        const filename = try std.fs.path.join(allocator, &.{ home, "previous-pids" });
        const contents = try std.fs.cwd().readFileAlloc(allocator, filename, 100);
        var pids = std.mem.tokenizeAny(u8, contents, "\r\n ");
        while (pids.next()) |value| {
            const pid = try std.fmt.parseInt(u32, value, 10);
            if (OpenProcess(std.os.windows.SYNCHRONIZE, 0, pid)) |process| {
                defer std.os.windows.CloseHandle(process);
                try std.os.windows.WaitForSingleObject(process, 0);
            }
        }
        return;
    }
    if (std.mem.eql(u8, arguments[arguments.len - 1], "fixture-child")) {
        try ready(allocator, home, "child");
        std.Thread.sleep(60 * std.time.ns_per_s);
        return;
    }
    var child = std.process.Child.init(&.{ arguments[0], "fixture-child" }, allocator);
    child.create_no_window = true;
    if (std.mem.endsWith(u8, arguments[arguments.len - 1], "/quiet")) {
        std.fs.File.stdout().close();
        std.fs.File.stderr().close();
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
    }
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
