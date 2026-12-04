const std = @import("std");
const builtin = @import("builtin");
const desktop_worker = @import("desktop_worker.zig");
const local_http = @import("local_http.zig");
const paths = @import("paths.zig");
const App = @import("workflow.zig").App;

const lifetime_seconds = 10 * std.time.s_per_min;
const max_clients = 4;
const secret_size = 32;
const loopback = [4]u8{ 127, 0, 0, 1 };
const response_headers = [_]std.http.Header{
    .{ .name = "Cache-Control", .value = "no-store" },
    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
    .{ .name = "Referrer-Policy", .value = "no-referrer" },
    .{ .name = "Cross-Origin-Resource-Policy", .value = "same-origin" },
};

const Interface = struct {
    address: []const u8,
    name: []const u8,
    ip: u32,
    mask: u32,

    fn allows(self: Interface, address: std.net.Address) bool {
        return address.any.family == std.posix.AF.INET and
            address.in.sa.addr & self.mask == self.ip & self.mask;
    }
};

const Unix = if (builtin.os.tag != .windows) @cImport({
    @cInclude("ifaddrs.h");
    @cInclude("net/if.h");
    @cInclude("netinet/in.h");
}) else struct {};

const Windows = if (builtin.os.tag == .windows) @cImport({
    @cInclude("winsock2.h");
    @cInclude("windows.h");
    @cInclude("iphlpapi.h");
}) else struct {};

const Owner = struct {
    process: if (builtin.os.tag == .windows) std.os.windows.HANDLE else std.posix.pid_t,

    fn parentId() !u32 {
        if (builtin.os.tag != .windows) return @intCast(std.c.getppid());
        const win = std.os.windows;
        var info: win.PROCESS_BASIC_INFORMATION = undefined;
        if (win.ntdll.NtQueryInformationProcess(win.GetCurrentProcess(), .ProcessBasicInformation, &info, @sizeOf(@TypeOf(info)), null) != .SUCCESS)
            return error.TransferUnavailable;
        return std.math.cast(u32, info.InheritedFromUniqueProcessId) orelse error.TransferUnavailable;
    }

    fn open(pid: u32) !Owner {
        if (pid <= 1) return error.TransferUnavailable;
        if (builtin.os.tag == .windows)
            return .{ .process = Windows.OpenProcess(std.os.windows.SYNCHRONIZE, 0, pid) orelse return error.TransferUnavailable };
        const owner = Owner{ .process = std.math.cast(std.posix.pid_t, pid) orelse return error.TransferUnavailable };
        if (!owner.alive()) return error.TransferUnavailable;
        return owner;
    }

    fn alive(self: Owner) bool {
        if (builtin.os.tag == .windows) {
            std.os.windows.WaitForSingleObject(self.process, 0) catch |err| return err == error.WaitTimeOut;
            return false;
        }
        std.posix.kill(self.process, 0) catch return false;
        return true;
    }

    fn close(self: Owner) void {
        if (builtin.os.tag == .windows) std.os.windows.CloseHandle(self.process);
    }
};

fn privateIp(bytes: [4]u8) bool {
    return bytes[0] == 10 or
        (bytes[0] == 172 and bytes[1] >= 16 and bytes[1] <= 31) or
        (bytes[0] == 192 and bytes[1] == 168) or
        (bytes[0] == 169 and bytes[1] == 254);
}

fn addInterface(allocator: std.mem.Allocator, found: *std.ArrayList(Interface), ip: u32, mask: u32, name: []const u8) !void {
    const bytes: [4]u8 = @bitCast(ip);
    if (!privateIp(bytes) or mask == 0 or mask == std.math.maxInt(u32)) return;
    for (found.items) |item| if (item.ip == ip) return;
    try found.append(allocator, .{
        .name = try allocator.dupe(u8, name),
        .address = try std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] }),
        .ip = ip,
        .mask = mask,
    });
}

fn interfaces(allocator: std.mem.Allocator) ![]const Interface {
    var found: std.ArrayList(Interface) = .empty;
    if (builtin.os.tag == .windows) {
        const win = std.os.windows;
        const system = try win.LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("iphlpapi.dll"), .load_library_search_system32);
        defer win.FreeLibrary(system);
        const symbol = win.kernel32.GetProcAddress(system, "GetIpAddrTable") orelse return error.TransferNetworkUnavailable;
        const getIpAddrTable: *const fn (?*Windows.MIB_IPADDRTABLE, *u32, c_int) callconv(.winapi) u32 = @ptrCast(symbol);
        var size: u32 = 0;
        if (getIpAddrTable(null, &size, 1) != 122) return error.TransferNetworkUnavailable; // ERROR_INSUFFICIENT_BUFFER
        const memory = try allocator.alignedAlloc(u8, .of(Windows.MIB_IPADDRTABLE), size);
        defer allocator.free(memory);
        const table: *Windows.MIB_IPADDRTABLE = @ptrCast(memory.ptr);
        if (getIpAddrTable(table, &size, 1) != 0) return error.TransferNetworkUnavailable;
        const rows: [*]const Windows.MIB_IPADDRROW = @ptrCast(&table.table);
        const available = (memory.len - @offsetOf(Windows.MIB_IPADDRTABLE, "table")) / @sizeOf(Windows.MIB_IPADDRROW);
        for (rows[0..@min(table.dwNumEntries, available)]) |row| {
            if (row.wType & (Windows.MIB_IPADDR_DISCONNECTED | Windows.MIB_IPADDR_DELETED | Windows.MIB_IPADDR_TRANSIENT) != 0) continue;
            try addInterface(allocator, &found, row.dwAddr, row.dwMask, "");
        }
    } else {
        var addresses: [*c]Unix.struct_ifaddrs = null;
        if (Unix.getifaddrs(&addresses) != 0) return error.TransferNetworkUnavailable;
        defer Unix.freeifaddrs(addresses);
        var node = addresses;
        while (node != null) : (node = node.*.ifa_next) {
            if (node.*.ifa_flags & Unix.IFF_UP == 0 or node.*.ifa_flags & Unix.IFF_POINTOPOINT != 0 or
                node.*.ifa_addr == null or node.*.ifa_addr.*.sa_family != Unix.AF_INET or node.*.ifa_netmask == null) continue;
            const ip: *const Unix.struct_sockaddr_in = @ptrCast(@alignCast(node.*.ifa_addr));
            const mask: *const Unix.struct_sockaddr_in = @ptrCast(@alignCast(node.*.ifa_netmask));
            const name = std.mem.span(node.*.ifa_name);
            try addInterface(allocator, &found, ip.sin_addr.s_addr, mask.sin_addr.s_addr, if (std.unicode.utf8ValidateSlice(name)) name else "");
        }
    }
    return found.items;
}

const NetworkOption = struct { address: []const u8, name: []const u8 };

pub fn availableInterfaces(allocator: std.mem.Allocator) ![]const NetworkOption {
    const available = interfaces(allocator) catch return error.TransferNetworkUnavailable;
    const result = try allocator.alloc(NetworkOption, available.len);
    for (available, result) |item, *entry| entry.* = .{ .address = item.address, .name = item.name };
    return result;
}

pub fn open(app: App, id: u64, address: []const u8, output: *std.Io.Writer) !void {
    desktop_worker.open(app.allocator, "--transfer-worker", .{
        .op = "transfer_open",
        .id = id,
        .address = address,
        .owner_pid = try Owner.parentId(),
    }, output) catch return error.TransferUnavailable;
}

pub fn stop(port: u16, secret: []const u8) !void {
    if (port == 0 or secret.len != secret_size) return error.TransferUnavailable;
    for (secret) |byte| if (!std.ascii.isHex(byte)) return error.TransferUnavailable;
    const address = std.net.Address.initIp4(loopback, port);
    const stream = std.net.tcpConnectToAddress(address) catch |err| switch (err) {
        error.ConnectionRefused => return, // Already stopped or expired.
        else => return error.TransferUnavailable,
    };
    defer stream.close();
    try local_http.configureSocket(stream);
    var message: [128]u8 = undefined;
    var request = stream.writer(&message);
    try request.interface.print("POST /{s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n", .{ secret, port });
    try request.interface.flush();
    var head: [1024]u8 = undefined;
    const stopping = std.atomic.Value(bool).init(false);
    const reply = try local_http.readHead(stream, &head, &stopping) orelse return error.TransferUnavailable;
    if (!std.mem.startsWith(u8, reply, "HTTP/1.1 204 ")) return error.TransferUnavailable;
}

const Session = struct {
    file: std.fs.File,
    disposition: []const u8,
    address: Interface,
    transfer_host: []const u8,
    control_host: []const u8,
    transfer_secret: [secret_size]u8,
    control_secret: [secret_size]u8,
    stopping: std.atomic.Value(bool) = .init(false),
    clients: std.atomic.Value(usize) = .init(0),
};

fn randomSecret() [secret_size]u8 {
    var bytes: [secret_size / 2]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

fn contentDisposition(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var encoded: std.Io.Writer.Allocating = .init(allocator);
    const writer = &encoded.writer;
    try writer.writeAll("attachment; filename=\"");
    for (name) |byte| try writer.writeByte(if (std.ascii.isAlphanumeric(byte) or
        byte == ' ' or byte == '.' or byte == '-' or byte == '_') byte else '_');
    try writer.writeByte('"');
    if (std.unicode.utf8ValidateSlice(name)) {
        try writer.writeAll("; filename*=UTF-8''");
        try (std.Uri.Component{ .raw = name }).formatEscaped(writer);
    }
    return encoded.written();
}

pub fn serve(app: App, id: u64, address: []const u8, owner_pid: u32, output: *std.Io.Writer) !void {
    const owner = try Owner.open(owner_pid);
    defer owner.close();
    const interface = for (interfaces(app.allocator) catch return error.TransferNetworkUnavailable) |item| {
        if (std.mem.eql(u8, address, item.address)) break item;
    } else return error.TransferNetworkUnavailable;
    const media = app.mediaItem(id, false) catch return error.TransferFileUnavailable;
    if (!std.fs.path.isAbsolute(media.path)) return error.TransferFileUnavailable;
    const file = paths.openRegularFile(media.path) catch return error.TransferFileUnavailable;
    defer file.close();

    const bind = std.net.Address.initIp4(@bitCast(interface.ip), 0);
    var server = bind.listen(.{ .kernel_backlog = max_clients }) catch return error.TransferNetworkUnavailable;
    errdefer server.deinit();
    var control = try std.net.Address.initIp4(loopback, 0).listen(.{ .kernel_backlog = 2 });
    errdefer control.deinit();
    const port = control.listen_address.getPort();
    var session = Session{
        .file = file,
        .disposition = try contentDisposition(app.allocator, std.fs.path.basename(media.path)),
        .address = interface,
        .transfer_host = try std.fmt.allocPrint(app.allocator, "{s}:{d}", .{ address, server.listen_address.getPort() }),
        .control_host = try std.fmt.allocPrint(app.allocator, "127.0.0.1:{d}", .{port}),
        .transfer_secret = randomSecret(),
        .control_secret = randomSecret(),
    };
    const endpoint = try std.fmt.allocPrint(app.allocator, "http://{s}/{s}", .{ session.transfer_host, &session.transfer_secret });
    try std.json.Stringify.value(.{ .ok = true, .data = .{
        .endpoint = endpoint,
        .port = port,
        .stop_token = &session.control_secret,
        .expires_in = lifetime_seconds,
    } }, .{}, output);
    try output.writeByte('\n');
    try output.flush();

    // The receipt has been sent. Errors from this point only end the share.
    runServer(&session, &server, &control, owner, lifetime_seconds * std.time.ns_per_s) catch {};
}

fn runServer(session: *Session, server: *std.net.Server, control: *std.net.Server, owner: Owner, lifetime: u64) !void {
    var stopping_client: ?std.net.Stream = null;
    defer {
        session.stopping.store(true, .release);
        control.deinit();
        server.deinit();
        if (stopping_client) |stream| {
            defer stream.close();
            var writer = stream.writer(&.{});
            writer.interface.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch {};
        }
        while (session.clients.load(.acquire) != 0) std.Thread.sleep(10 * std.time.ns_per_ms);
    }
    var timer = try std.time.Timer.start();
    var pollers = [_]std.posix.pollfd{
        .{ .fd = control.stream.handle, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 },
    };
    while (timer.read() < lifetime and owner.alive() and !session.stopping.load(.acquire)) {
        if (try std.posix.poll(&pollers, 250) == 0) continue;
        if (pollers[0].revents & std.posix.POLL.IN != 0) {
            const connection = try control.accept();
            if (handleRequest(session, connection.stream, true) catch false) {
                stopping_client = connection.stream;
                break;
            }
            connection.stream.close();
        }
        if (pollers[1].revents & std.posix.POLL.IN == 0 or timer.read() >= lifetime or !owner.alive()) continue;
        const connection = try server.accept();
        if (!session.address.allows(connection.address) or session.clients.load(.acquire) >= max_clients) {
            connection.stream.close();
            continue;
        }
        _ = session.clients.fetchAdd(1, .monotonic);
        const client = std.Thread.spawn(.{}, handleClient, .{ session, connection.stream }) catch {
            connection.stream.close();
            _ = session.clients.fetchSub(1, .release);
            continue;
        };
        client.detach();
    }
}

fn handleClient(session: *Session, stream: std.net.Stream) void {
    defer _ = session.clients.fetchSub(1, .release);
    defer stream.close();
    _ = handleRequest(session, stream, false) catch {};
}

fn authorize(request: *const std.http.Server.Request, host: []const u8, secret: [secret_size]u8) bool {
    if (request.head.expect != null or (request.head.content_length orelse 0) != 0 or request.head.transfer_encoding != .none) return false;
    const target = request.head.target;
    if (target.len != 1 + secret_size or target[0] != '/' or
        !std.crypto.timing_safe.eql([secret_size]u8, target[1..][0..secret_size].*, secret)) return false;
    var matching_host = false;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "origin")) return false;
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            if (matching_host or !std.mem.eql(u8, header.value, host)) return false;
            matching_host = true;
        }
    }
    return matching_host;
}

/// A true result asks the accept loop to stop and acknowledge closure.
fn handleRequest(session: *Session, stream: std.net.Stream, control: bool) !bool {
    try local_http.configureSocket(stream);
    var buffer: [8192]u8 = undefined;
    const head = try local_http.readHead(stream, &buffer, &session.stopping) orelse return false;
    var reader = std.Io.Reader.fixed(head);
    var output: [4096]u8 = undefined;
    var writer = stream.writer(&output);
    var server = std.http.Server.init(&reader, &writer.interface);
    var request = try server.receiveHead();
    const host = if (control) session.control_host else session.transfer_host;
    const secret = if (control) session.control_secret else session.transfer_secret;
    if (!authorize(&request, host, secret)) {
        try request.respond("", .{ .status = .not_found, .keep_alive = false });
        return false;
    }
    if (control and request.head.method == .POST) return true;
    if (control or (request.head.method != .GET and request.head.method != .HEAD)) {
        try request.respond("", .{ .status = .method_not_allowed, .keep_alive = false });
        return false;
    }

    const headers = response_headers ++ [_]std.http.Header{
        .{ .name = "Content-Type", .value = "application/octet-stream" },
        .{ .name = "Content-Disposition", .value = session.disposition },
    };
    try local_http.sendFile(&request, session.file, try session.file.getEndPos(), headers, &session.stopping);
    return false;
}

test "download headers encode untrusted filenames" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(
        "attachment; filename=\"___nuit_2.mp4\"; filename*=UTF-8''%C3%80%22nuit%0D2.mp4",
        try contentDisposition(arena.allocator(), "À\"nuit\r2.mp4"),
    );
}

test "phone transfer only selects private LAN addresses" {
    try std.testing.expect(privateIp(.{ 10, 0, 0, 10 }));
    try std.testing.expect(privateIp(.{ 172, 31, 4, 5 }));
    try std.testing.expect(privateIp(.{ 192, 168, 1, 1 }));
    try std.testing.expect(privateIp(.{ 169, 254, 8, 9 }));
    try std.testing.expect(!privateIp(loopback));
    try std.testing.expect(!privateIp(.{ 172, 32, 1, 1 }));
    try std.testing.expect(!privateIp(.{ 1, 1, 1, 1 }));
}

test "phone transfer times out even without a request" {
    const owner = try Owner.open(try Owner.parentId());
    defer owner.close();
    const address = std.net.Address.initIp4(loopback, 0);
    var server = try address.listen(.{});
    var control = address.listen(.{}) catch |err| {
        server.deinit();
        return err;
    };
    var session: Session = undefined;
    session.stopping = .init(false);
    session.clients = .init(0);
    try runServer(&session, &server, &control, owner, 10 * std.time.ns_per_ms);
    try std.testing.expect(session.stopping.load(.acquire));
}

test {
    _ = local_http;
}
