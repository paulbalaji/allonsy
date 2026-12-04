const std = @import("std");
const builtin = @import("builtin");

pub fn readable(stream: std.net.Stream, timeout_ms: i32) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, timeout_ms) != 0;
}

pub fn configureSocket(stream: std.net.Stream) !void {
    if (builtin.os.tag == .windows) {
        const limit: u32 = 2000;
        try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&limit));
    } else {
        const limit = std.posix.timeval{ .sec = 2, .usec = 0 };
        try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&limit));
        if (builtin.os.tag == .macos) {
            const enabled: c_int = 1;
            try std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, std.mem.asBytes(&enabled));
        }
    }
}

pub fn readHead(stream: std.net.Stream, buffer: []u8, stopping: *const std.atomic.Value(bool)) !?[]const u8 {
    var socket_reader = stream.reader(&.{});
    var received: usize = 0;
    var timer = try std.time.Timer.start();
    return while (!stopping.load(.acquire) and timer.read() < 2 * std.time.ns_per_s) {
        if (std.mem.indexOf(u8, buffer[0..received], "\r\n\r\n")) |end| break buffer[0 .. end + 4];
        if (received == buffer.len) return null;
        if (!try readable(stream, 100)) continue;
        var destinations = [_][]u8{buffer[received..]};
        const count = try socket_reader.interface().readVec(&destinations);
        if (count == 0) return null;
        received += count;
    } else null;
}

const Range = struct { first: u64, last: u64 };

fn parseRange(value: []const u8, size: u64) ?Range {
    if (size == 0 or !std.mem.startsWith(u8, value, "bytes=")) return null;
    const range = value["bytes=".len..];
    if (std.mem.indexOfScalar(u8, range, ',') != null) return null;
    const sep = std.mem.indexOfScalar(u8, range, '-') orelse return null;
    if (sep == 0) {
        const suffix = std.fmt.parseUnsigned(u64, range[1..], 10) catch return null;
        if (suffix == 0) return null;
        return .{ .first = size - @min(suffix, size), .last = size - 1 };
    }
    const first = std.fmt.parseUnsigned(u64, range[0..sep], 10) catch return null;
    const last = if (sep + 1 == range.len) size - 1 else std.fmt.parseUnsigned(u64, range[sep + 1 ..], 10) catch return null;
    if (first >= size or first > last) return null;
    return .{ .first = first, .last = @min(last, size - 1) };
}

pub fn sendFile(request: *std.http.Server.Request, file: std.fs.File, size: u64, extra_headers: []const std.http.Header, stopping: *const std.atomic.Value(bool)) !void {
    var headers = request.iterateHeaders();
    var range_header: ?[]const u8 = null;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "range")) {
            range_header = header.value;
            break;
        }
    }
    var range_value: [128]u8 = undefined;
    var response_headers: [16]std.http.Header = undefined;
    @memcpy(response_headers[0..extra_headers.len], extra_headers);
    var header_count = extra_headers.len;
    response_headers[header_count] = .{ .name = "Accept-Ranges", .value = "bytes" };
    header_count += 1;
    const range: Range = if (range_header) |value| parseRange(value, size) orelse {
        const content_range = try std.fmt.bufPrint(&range_value, "bytes */{d}", .{size});
        response_headers[header_count] = .{ .name = "Content-Range", .value = content_range };
        header_count += 1;
        try request.respond("", .{
            .status = .range_not_satisfiable,
            .keep_alive = false,
            .extra_headers = response_headers[0..header_count],
        });
        return;
    } else .{ .first = 0, .last = size -| 1 };
    const partial = range_header != null;
    if (partial) {
        response_headers[header_count] = .{
            .name = "Content-Range",
            .value = try std.fmt.bufPrint(&range_value, "bytes {d}-{d}/{d}", .{ range.first, range.last, size }),
        };
        header_count += 1;
    }
    var body_buffer: [4096]u8 = undefined;
    const length = if (size == 0) 0 else range.last - range.first + 1;
    var body = try request.respondStreaming(&body_buffer, .{
        .content_length = length,
        .respond_options = .{
            .status = if (partial) .partial_content else .ok,
            .keep_alive = false,
            .extra_headers = response_headers[0..header_count],
        },
    });
    if (request.head.method == .HEAD) return body.http_protocol_output.flush();
    var remaining = length;
    var offset = range.first;
    var data: [64 * 1024]u8 = undefined;
    while (remaining > 0) {
        if (stopping.load(.acquire)) return;
        const count = try file.pread(data[0..@intCast(@min(data.len, remaining))], offset);
        if (count == 0) return error.EndOfStream;
        try body.writer.writeAll(data[0..count]);
        offset += count;
        remaining -= count;
    }
    try body.end();
}

test "file ranges clamp endpoints and reject multiple or invalid ranges" {
    const expect = std.testing.expectEqual;
    try expect(@as(?Range, .{ .first = 4, .last = 9 }), parseRange("bytes=4-", 10));
    try expect(@as(?Range, .{ .first = 0, .last = 9 }), parseRange("bytes=0-99", 10));
    try expect(@as(?Range, .{ .first = 6, .last = 9 }), parseRange("bytes=-4", 10));
    try expect(@as(?Range, null), parseRange("bytes=10-", 10));
    try expect(@as(?Range, null), parseRange("bytes=-0", 10));
    try expect(@as(?Range, null), parseRange("bytes=0-1,4-9", 10));
}
