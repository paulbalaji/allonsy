const std = @import("std");
const builtin = @import("builtin");

/// Starts a detached desktop request worker. The first line is its reply to
/// the host. The worker owns its lifetime after publishing that receipt.
pub fn open(allocator: std.mem.Allocator, argument: []const u8, request: anytype, output: *std.Io.Writer) !void {
    const executable = try std.fs.selfExePathAlloc(allocator);
    defer allocator.free(executable);
    var process = std.process.Child.init(&.{ executable, argument }, allocator);
    process.stdin_behavior = .Pipe;
    process.stdout_behavior = .Pipe;
    process.stderr_behavior = .Ignore;
    if (builtin.os.tag == .windows) {
        // The detached worker must not keep the host's one-shot pipes open.
        try @import("windows.zig").isolateStandardPipes();
        process.create_no_window = true;
    }
    try process.spawn();
    errdefer _ = process.kill() catch {};
    try process.waitForSpawn();

    var input = process.stdin.?.writerStreaming(&.{});
    try std.json.Stringify.value(request, .{}, &input.interface);
    process.stdin.?.close();
    process.stdin = null;

    var buffer: [1024]u8 = undefined;
    var response = process.stdout.?.readerStreaming(&buffer);
    const receipt = try response.interface.takeDelimiterExclusive('\n');
    if (receipt.len == 0) return error.NoWorkerReceipt;
    try output.writeAll(receipt);
    try output.flush();
    process.stdout.?.close();
    process.stdout = null;
    if (builtin.os.tag == .windows) {
        std.os.windows.CloseHandle(process.thread_handle);
        std.os.windows.CloseHandle(process.id);
    }
}
