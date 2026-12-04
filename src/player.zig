const std = @import("std");
const builtin = @import("builtin");
const download = @import("download.zig");
const library = @import("library.zig");
const paths = @import("paths.zig");
const App = @import("workflow.zig").App;

pub const Target = enum { mp4, webm };

const idle_limit = 90 * std.time.ns_per_s;
const preparation_limit = 20 * std.time.ns_per_min;
const maximum_preview_size = 2 * 1024 * 1024 * 1024;
const max_clients = 8;

/// The host's request process can exit after it receives the player's endpoint.
/// The player exits independently on close, loss of the browser heartbeat, or error.
pub fn open(app: App, id: u64, target: Target, transcode: bool, output: *std.Io.Writer) !void {
    const executable = try std.fs.selfExePathAlloc(app.allocator);
    defer app.allocator.free(executable);
    var process = std.process.Child.init(&.{ executable, "--player-worker" }, app.allocator);
    process.stdin_behavior = .Pipe;
    process.stdout_behavior = .Pipe;
    process.stderr_behavior = .Ignore;
    if (builtin.os.tag == .windows) {
        // The detached player has its own pipes. Keeping the host's inherited
        // pipes open would keep the one-shot response from reaching EOF.
        try @import("windows.zig").isolateStandardPipes();
        process.create_no_window = true;
    }
    try process.spawn();
    errdefer _ = process.kill() catch {};
    try process.waitForSpawn();

    var input = process.stdin.?.writerStreaming(&.{});
    try std.json.Stringify.value(.{ .op = "player_open", .id = id, .player_target = @tagName(target), .transcode = transcode }, .{}, &input.interface);
    process.stdin.?.close();
    process.stdin = null;

    var buffer: [1024]u8 = undefined;
    var response = process.stdout.?.readerStreaming(&buffer);
    const receipt = try response.interface.takeDelimiterExclusive('\n');
    if (receipt.len == 0) return error.PlayerUnavailable;
    try output.writeAll(receipt);
    process.stdout.?.close();
    process.stdout = null;
    if (builtin.os.tag == .windows) {
        std.os.windows.CloseHandle(process.thread_handle);
        std.os.windows.CloseHandle(process.id);
    }
}

const MediaType = struct {
    format: []const u8,
    mime: ?[]const u8 = null,
};

fn mediaType(path: []const u8) ?MediaType {
    const extension = std.fs.path.extension(path);
    const formats = .{
        .{ ".mp4", "mov", "video/mp4" },
        .{ ".m4v", "mov", "video/mp4" },
        .{ ".m4a", "mov", "audio/mp4" },
        .{ ".mov", "mov", null },
        .{ ".mkv", "matroska", null },
        .{ ".webm", "matroska", "video/webm" },
        .{ ".mp3", "mp3", "audio/mpeg" },
        .{ ".aac", "aac", null },
        .{ ".ogg", "ogg", "audio/ogg" },
        .{ ".oga", "ogg", "audio/ogg" },
        .{ ".opus", "ogg", "audio/ogg" },
        .{ ".flac", "flac", "audio/flac" },
        .{ ".wav", "wav", "audio/wav" },
        .{ ".avi", "avi", null },
        .{ ".flv", "flv", null },
        .{ ".mpeg", "mpeg", null },
        .{ ".mpg", "mpeg", null },
        .{ ".ts", "mpegts", null },
    };
    inline for (formats) |format| {
        if (std.ascii.eqlIgnoreCase(extension, format[0])) return .{ .format = format[1], .mime = format[2] };
    }
    return null;
}

const Preparation = enum(u8) { preparing, ready, missing_tool, failed };

const Session = struct {
    app: App,
    path: []const u8,
    media_type: MediaType,
    target: Target,
    transcode: bool,
    secret: []const u8,
    host: []const u8,
    state: std.atomic.Value(Preparation) = .init(.preparing),
    stopping: std.atomic.Value(bool) = .init(false),
    clients: std.atomic.Value(usize) = .init(0),
    activity: std.atomic.Value(u32) = .init(0),

    // Owned by preparation until it publishes ready with release ordering.
    media: std.fs.File = undefined,
    subtitle: ?std.fs.File = null,
    mime: []const u8 = undefined,
    preview_dir: ?[]const u8 = null,
    thumbnail_mutex: std.Thread.Mutex = .{},
    thumbnail_attempts: u8 = 0,

    fn prepare(self: *Session) void {
        self.prepareMedia() catch |err| {
            self.state.store(if (err == error.PreviewFfmpegMissing) .missing_tool else .failed, .release);
            return;
        };
        self.state.store(.ready, .release);
    }

    fn prepareMedia(self: *Session) !void {
        const arena = self.app.allocator;
        if (!self.transcode) {
            if (self.media_type.mime) |mime| {
                self.media = try paths.openRegularFile(self.path);
                errdefer self.media.close();
                if ((try self.media.getEndPos()) == 0) return error.PreviewMediaUnavailable;
                self.mime = mime;
                self.subtitle = self.sidecar(arena);
                return;
            }
        }

        var diagnostics: std.Io.Writer.Discarding = .init(&.{});
        const ffmpeg = download.findFfmpeg(arena, self.app.env, &diagnostics.writer) catch return error.PreviewFfmpegMissing;
        const full_dir = try self.prepareDirectory();

        const target = self.target;
        const filename = if (target == .mp4) "preview.mp4" else "preview.webm";
        const preview_path = try std.fs.path.join(arena, &.{ full_dir, filename });
        const common: []const []const u8 = &.{
            ffmpeg,       "-hide_banner",         "-loglevel",           "error",     "-nostdin",      "-y",
            "-max_alloc", "134217728",            "-protocol_whitelist", "file,pipe", "-threads",      "2",
            "-f",         self.media_type.format, "-i",                  self.path,   "-map",          "0:V:0?",
            "-map",       "0:a:0?",               "-map_metadata",       "-1",        "-map_chapters", "-1",
        };
        const mp4_flags: []const []const u8 = &.{ "-movflags", "+faststart" };
        const format_flags = if (target == .mp4) mp4_flags else &.{};
        const destination: []const []const u8 = &.{ "-fs", "2147483648", preview_path };
        // MKV files containing supported codecs are inexpensive to remux.
        // The UI can request a browser-compatible encode if its decoder rejects the result.
        if (!self.transcode) {
            const args = try std.mem.concat(arena, []const u8, &.{ common, &.{ "-c", "copy" }, format_flags, destination });
            if (try self.runFfmpeg(args, null)) {
                try self.openPreview(preview_path, ffmpeg, full_dir);
                return;
            }
            if (self.stopping.load(.acquire)) return error.PlayerClosed;
        }

        const video_codec: []const []const u8 = if (target == .mp4)
            &.{ "-c:v", "libx264", "-preset", "veryfast", "-crf", "24", "-c:a", "aac", "-ac", "2" }
        else
            &.{ "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "6", "-crf", "34", "-b:v", "0", "-c:a", "libopus", "-ac", "2" };
        const scale: []const []const u8 = &.{
            "-vf",             "scale=w=min(iw\\,1920):h=min(ih\\,1080):force_original_aspect_ratio=decrease:force_divisible_by=2",
            "-pix_fmt",        "yuv420p",
            "-filter_threads", "2",
            "-threads",        "2",
        };
        const args = try std.mem.concat(arena, []const u8, &.{ common, video_codec, scale, format_flags, destination });
        if (!try self.runFfmpeg(args, null)) return error.PreviewConversionFailed;
        try self.openPreview(preview_path, ffmpeg, full_dir);
    }

    fn prepareDirectory(self: *Session) ![]const u8 {
        const allocator = self.app.allocator;
        const base = if (builtin.os.tag == .windows) blk: {
            if (self.app.env.get("LOCALAPPDATA")) |local| {
                if (std.fs.path.isAbsolute(local)) break :blk try std.fs.path.join(allocator, &.{ local, "Temp" });
            }
            break :blk self.app.env.get("TEMP") orelse return error.NoTempDirectory;
        } else self.app.env.get("TMPDIR") orelse "/tmp";
        if (!std.fs.path.isAbsolute(base)) return error.NoTempDirectory;

        // Temporary directory names may be visible to other local accounts.
        // Never use the HTTP capability as a filesystem name.
        var random: [16]u8 = undefined;
        std.crypto.random.bytes(&random);
        const name = "allonsy-preview-" ++ std.fmt.bytesToHex(random, .lower);
        const path = try std.fs.path.join(allocator, &.{ base, name });
        if (builtin.os.tag == .windows) {
            try std.fs.cwd().makeDir(path);
        } else {
            try std.posix.mkdir(path, 0o700);
        }
        self.preview_dir = path;
        return path;
    }

    fn openPreview(self: *Session, preview_path: []const u8, ffmpeg: []const u8, directory: []const u8) !void {
        self.media = try paths.openRegularFile(preview_path);
        errdefer self.media.close();
        const size = try self.media.getEndPos();
        if (size == 0 or size >= maximum_preview_size) return error.PreviewSizeLimit;
        self.mime = if (self.target == .mp4) "video/mp4" else "video/webm";
        self.subtitle = self.sidecar(self.app.allocator);
        if (self.subtitle == null and !self.stopping.load(.acquire)) {
            const subtitle_path = try std.fs.path.join(self.app.allocator, &.{ directory, "caption.vtt" });
            const args: []const []const u8 = &.{
                ffmpeg,       "-hide_banner", "-loglevel",           "error",     "-nostdin", "-y",
                "-max_alloc", "134217728",    "-protocol_whitelist", "file,pipe", "-f",       self.media_type.format,
                "-i",         self.path,      "-map",                "0:s:0",     "-c:s",     "webvtt",
                "-fs",        "4194304",      subtitle_path,
            };
            if (self.runFfmpeg(args, null) catch false) self.subtitle = openSubtitle(subtitle_path);
        }
    }

    fn sidecar(self: *Session, allocator: std.mem.Allocator) ?std.fs.File {
        const extension = std.fs.path.extension(self.path);
        const path = std.fmt.allocPrint(allocator, "{s}.vtt", .{self.path[0 .. self.path.len - extension.len]}) catch return null;
        defer allocator.free(path);
        if (openSubtitle(path)) |file| return file;

        const folder = std.fs.path.dirname(self.path) orelse return null;
        const source = std.fs.path.stem(self.path);
        var directory = std.fs.openDirAbsolute(folder, .{ .iterate = true }) catch return null;
        defer directory.close();
        var iterator = directory.iterate();
        var selected: ?struct { name: []const u8, file: std.fs.File } = null;
        defer if (selected) |match| allocator.free(match.name);
        while (!self.stopping.load(.acquire)) {
            const entry = (iterator.next() catch null) orelse break;
            if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(entry.name), ".vtt")) continue;
            const stem = std.fs.path.stem(entry.name);
            const exact = std.mem.eql(u8, source, stem);
            if (!exact and !std.mem.eql(u8, source, library.subtitleLanguageStem(stem) orelse continue)) continue;
            if (selected) |match| {
                if (!exact and !std.mem.lessThan(u8, entry.name, match.name)) continue;
            }
            const subtitle_path = std.fs.path.join(allocator, &.{ folder, entry.name }) catch break;
            defer allocator.free(subtitle_path);
            const file = openSubtitle(subtitle_path) orelse continue;
            if (exact) {
                if (selected) |match| match.file.close();
                return file;
            }
            const name = allocator.dupe(u8, entry.name) catch {
                file.close();
                break;
            };
            if (selected) |match| {
                match.file.close();
                allocator.free(match.name);
            }
            selected = .{ .name = name, .file = file };
        }
        return if (selected) |match| match.file else null;
    }

    fn thumbnail(self: *Session, time: []const u8) !?std.fs.File {
        const seconds = std.fmt.parseUnsigned(u32, time, 10) catch return null;
        if (seconds > 365 * 24 * 60 * 60 or !self.thumbnail_mutex.tryLock()) return null;
        defer self.thumbnail_mutex.unlock();
        if (self.stopping.load(.acquire)) return null;
        if (!std.mem.startsWith(u8, self.mime, "video/")) return null;
        const directory = self.preview_dir orelse try self.prepareDirectory();
        const allocator = self.app.allocator;
        const name = try std.fmt.allocPrint(allocator, "timeline-{d}.jpg", .{seconds});
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ directory, name });
        defer allocator.free(path);
        if (paths.openRegularFile(path)) |file| return file else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        if (self.thumbnail_attempts >= 24) return null;
        var diagnostics: std.Io.Writer.Discarding = .init(&.{});
        const ffmpeg = download.findFfmpeg(allocator, self.app.env, &diagnostics.writer) catch return null;
        self.thumbnail_attempts += 1;
        const args: []const []const u8 = &.{
            ffmpeg,            "-hide_banner",         "-loglevel",           "error",                                              "-nostdin", "-y",
            "-max_alloc",      "134217728",            "-protocol_whitelist", "file",                                               "-threads", "1",
            "-f",              self.media_type.format, "-ss",                 time,                                                 "-i",       self.path,
            "-map",            "0:V:0",                "-frames:v",           "1",                                                  "-an",      "-sn",
            "-filter_threads", "1",                    "-vf",                 "scale=192:108:force_original_aspect_ratio=decrease", "-c:v",     "mjpeg",
            "-threads",        "1",                    "-f",                  "mjpeg",                                              path,
        };
        if (self.runFfmpeg(args, 6 * std.time.ns_per_s) catch false) {
            const file = paths.openRegularFile(path) catch return null;
            const size = file.getEndPos() catch 0;
            if (size > 0 and size < 256 * 1024) return file;
            file.close();
        }
        std.fs.deleteFileAbsolute(path) catch {};
        return null;
    }

    const ProcessDeadline = struct {
        session: *Session,
        timer: std.time.Timer,
        timeout: ?u64,

        fn readStop(context: *const anyopaque) !?download.Interruption {
            const self: *const ProcessDeadline = @ptrCast(@alignCast(context));
            if (self.session.stopping.load(.acquire)) return .cancel;
            var timer = self.timer;
            if (self.timeout) |limit| if (timer.read() >= limit) return .cancel;
            return null;
        }
    };

    fn runFfmpeg(self: *Session, args: []const []const u8, timeout: ?u64) !bool {
        var sink: std.Io.Writer.Discarding = .init(&.{});
        var action: ?download.Interruption = null;
        const deadline: ProcessDeadline = .{ .session = self, .timer = try std.time.Timer.start(), .timeout = timeout };
        const status = try download.runHook(self.app.allocator, self.app.env, args, &sink.writer, .{
            .log = &sink.writer,
            .results_path = "",
            .live = false,
            .process_group_key = self.secret,
            .control = .{ .context = &deadline, .read = ProcessDeadline.readStop, .applied = &action },
        });
        return status == 0 and action == null;
    }
};

fn openSubtitle(path: []const u8) ?std.fs.File {
    const file = paths.openRegularFile(path) catch return null;
    const size = file.getEndPos() catch 0;
    if (size == 0 or size >= 4 * 1024 * 1024) {
        file.close();
        return null;
    }
    var prefix: [10]u8 = undefined;
    const count = file.preadAll(&prefix, 0) catch 0;
    const contents = prefix[0..count];
    const text = if (std.mem.startsWith(u8, contents, "\xef\xbb\xbf")) contents[3..] else contents;
    if (std.mem.startsWith(u8, text, "WEBVTT") and text.len > 6 and std.ascii.isWhitespace(text[6])) return file;
    file.close();
    return null;
}

pub fn serve(app: App, id: u64, target: Target, transcode: bool, output: *std.Io.Writer) !void {
    const item = app.mediaItem(id, false) catch |err| switch (err) {
        error.Reported => return error.PreviewMediaUnavailable,
        else => return err,
    };
    const path = item.path;
    if (!std.fs.path.isAbsolute(path)) return error.PreviewMediaUnavailable;
    const stat = std.fs.cwd().statFile(path) catch return error.PreviewMediaUnavailable;
    if (stat.kind != .file or stat.size == 0) return error.PreviewMediaUnavailable;
    const media_type = mediaType(path) orelse return error.PreviewUnsupported;

    var server = try std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0).listen(.{ .kernel_backlog = max_clients });
    defer server.deinit();
    var random: [16]u8 = undefined;
    std.crypto.random.bytes(&random);
    const secret = std.fmt.bytesToHex(random, .lower);
    const host = try std.fmt.allocPrint(app.allocator, "127.0.0.1:{d}", .{server.listen_address.getPort()});
    const endpoint = try std.fmt.allocPrint(app.allocator, "http://{s}/{s}/", .{ host, &secret });

    var session = Session{
        .app = app,
        .path = path,
        .media_type = media_type,
        .target = target,
        .transcode = transcode,
        .secret = &secret,
        .host = host,
    };
    const worker = try std.Thread.spawn(.{}, Session.prepare, .{&session});
    defer {
        session.stopping.store(true, .release);
        worker.join();
        while (session.clients.load(.acquire) != 0) std.Thread.sleep(10 * std.time.ns_per_ms);
        if (session.state.load(.acquire) == .ready) session.media.close();
        if (session.subtitle) |file| file.close();
        if (session.preview_dir) |directory| std.fs.deleteTreeAbsolute(directory) catch {};
    }
    try std.json.Stringify.value(.{ .ok = true, .data = .{ .endpoint = endpoint } }, .{}, output);
    try output.writeByte('\n');
    try output.flush();

    var timer = try std.time.Timer.start();
    var heartbeat: u32 = 0;
    var last_seen: u64 = 0;
    while (!session.stopping.load(.acquire)) {
        const now = timer.read();
        const activity = session.activity.load(.acquire);
        if (heartbeat != activity) {
            heartbeat = activity;
            last_seen = now;
        }
        if (now - last_seen >= idle_limit) break;
        if (now >= preparation_limit and session.state.load(.acquire) == .preparing) break;
        if (!try readable(server.stream, 250)) continue;
        const connection = try server.accept();
        if (session.clients.load(.acquire) >= max_clients) {
            connection.stream.close();
            continue;
        }
        _ = session.clients.fetchAdd(1, .monotonic);
        const client = std.Thread.spawn(.{}, handleClient, .{ &session, connection.stream }) catch {
            connection.stream.close();
            _ = session.clients.fetchSub(1, .release);
            continue;
        };
        client.detach();
    }
}

fn readable(stream: std.net.Stream, timeout_ms: i32) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, timeout_ms) != 0;
}

fn handleClient(session: *Session, stream: std.net.Stream) void {
    defer _ = session.clients.fetchSub(1, .release);
    defer stream.close();
    if (builtin.os.tag == .windows) {
        const limit: u32 = 2000;
        std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&limit)) catch return;
    } else {
        const limit = std.posix.timeval{ .sec = 2, .usec = 0 };
        std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&limit)) catch return;
        if (builtin.os.tag == .macos) {
            const enabled: c_int = 1;
            std.posix.setsockopt(stream.handle, std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, std.mem.asBytes(&enabled)) catch return;
        }
    }
    handleRequest(session, stream) catch {};
}

const common_headers = [_]std.http.Header{
    .{ .name = "Cache-Control", .value = "no-store" },
    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
    .{ .name = "Referrer-Policy", .value = "no-referrer" },
    .{ .name = "Vary", .value = "Origin" },
};

const CorsHeaders = [common_headers.len + 1]std.http.Header;

const app_origin = switch (builtin.os.tag) {
    .windows => "https://allonsy.test",
    .linux => "allonsy://app",
    else => "null",
};

fn handleRequest(session: *Session, stream: std.net.Stream) !void {
    var buffer: [8192]u8 = undefined;
    var socket_reader = stream.reader(&.{});
    var received: usize = 0;
    var timer = try std.time.Timer.start();
    const length = while (!session.stopping.load(.acquire) and timer.read() < 2 * std.time.ns_per_s) {
        if (std.mem.indexOf(u8, buffer[0..received], "\r\n\r\n")) |end| break end + 4;
        if (received == buffer.len) return;
        if (!try readable(stream, 100)) continue;
        var destinations = [_][]u8{buffer[received..]};
        const count = try socket_reader.interface().readVec(&destinations);
        if (count == 0) return;
        received += count;
    } else return;
    var reader = std.Io.Reader.fixed(buffer[0..length]);
    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(&write_buffer);
    var server = std.http.Server.init(&reader, &writer.interface);
    var request = try server.receiveHead();
    const authorized = authorize(session, &request) orelse {
        try request.respond("", .{ .status = .not_found, .keep_alive = false });
        return;
    };
    const route = authorized.route;
    const headers = common_headers ++ [_]std.http.Header{.{ .name = "Access-Control-Allow-Origin", .value = authorized.origin }};
    _ = session.activity.fetchAdd(1, .release);

    if (request.head.method == .OPTIONS) {
        try request.respond("", .{
            .status = .no_content,
            .keep_alive = false,
            .extra_headers = &(headers ++ [_]std.http.Header{
                .{ .name = "Access-Control-Allow-Methods", .value = "GET, HEAD, POST, OPTIONS" },
                .{ .name = "Access-Control-Allow-Headers", .value = "Range" },
                .{ .name = "Access-Control-Allow-Private-Network", .value = "true" },
            }),
        });
        return;
    }
    if (std.mem.eql(u8, route, "close") and request.head.method == .POST) {
        session.stopping.store(true, .release);
        try request.respond("", .{ .status = .no_content, .keep_alive = false, .extra_headers = &headers });
        return;
    }
    if (request.head.method != .GET and request.head.method != .HEAD) {
        try request.respond("", .{ .status = .method_not_allowed, .keep_alive = false, .extra_headers = &headers });
        return;
    }
    const status = session.state.load(.acquire);
    if (std.mem.eql(u8, route, "status")) {
        var bytes: [256]u8 = undefined;
        const response = try std.fmt.bufPrint(&bytes, "{{\"state\":\"{s}\",\"type\":\"{s}\",\"subtitle\":{s}}}", .{
            @tagName(status),
            if (status == .ready) session.mime else "",
            if (status == .ready and session.subtitle != null) "true" else "false",
        });
        try request.respond(response, .{
            .keep_alive = false,
            .extra_headers = &(headers ++ [_]std.http.Header{.{ .name = "Content-Type", .value = "application/json" }}),
        });
    } else if (status == .ready and std.mem.eql(u8, route, "media")) {
        try sendFile(session, &request, session.media, session.mime, headers);
    } else if (status == .ready and std.mem.eql(u8, route, "captions.vtt") and session.subtitle != null) {
        try sendFile(session, &request, session.subtitle.?, "text/vtt", headers);
    } else if (status == .ready and std.mem.startsWith(u8, route, "thumbnail/")) {
        const file = (session.thumbnail(route["thumbnail/".len..]) catch null) orelse {
            try request.respond("", .{ .status = .not_found, .keep_alive = false, .extra_headers = &headers });
            return;
        };
        defer file.close();
        try sendFile(session, &request, file, "image/jpeg", headers);
    } else {
        try request.respond("", .{ .status = .not_found, .keep_alive = false, .extra_headers = &headers });
    }
}

fn authorize(session: *const Session, request: *const std.http.Server.Request) ?struct { route: []const u8, origin: []const u8 } {
    if (request.head.expect != null or (request.head.content_length orelse 0) != 0 or
        request.head.transfer_encoding != .none) return null;
    var headers = request.iterateHeaders();
    var matching_host = false;
    var origin: ?[]const u8 = null;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            if (matching_host or !std.mem.eql(u8, header.value, session.host)) return null;
            matching_host = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            if (origin != null) return null;
            // WebKit can serialize a local document origin as null. Host and
            // the per-file capability are required independently of Origin.
            if (!std.mem.eql(u8, header.value, app_origin) and
                !(builtin.os.tag == .linux and std.mem.eql(u8, header.value, "null"))) return null;
            origin = header.value;
        }
    }
    if (!matching_host) return null;
    const target = request.head.target;
    const path_offset = 1 + session.secret.len;
    if (target.len <= path_offset or target[0] != '/' or target[path_offset] != '/' or
        !std.crypto.timing_safe.eql([32]u8, target[1..][0..32].*, session.secret[0..32].*)) return null;
    return .{ .route = target[path_offset + 1 ..], .origin = origin orelse app_origin };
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

fn sendFile(session: *Session, request: *std.http.Server.Request, file: std.fs.File, mime: []const u8, cors_headers: CorsHeaders) !void {
    const size = try file.getEndPos();
    var headers = request.iterateHeaders();
    var range_header: ?[]const u8 = null;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "range")) {
            range_header = header.value;
            break;
        }
    }
    var range_headers: [128]u8 = undefined;
    const range: Range = if (range_header) |value| parseRange(value, size) orelse {
        const content_range = try std.fmt.bufPrint(&range_headers, "bytes */{d}", .{size});
        try request.respond("", .{
            .status = .range_not_satisfiable,
            .keep_alive = false,
            .extra_headers = &(cors_headers ++ [_]std.http.Header{.{ .name = "Content-Range", .value = content_range }}),
        });
        return;
    } else .{ .first = 0, .last = size -| 1 };
    const partial = range_header != null;
    const base_headers = cors_headers ++ [_]std.http.Header{
        .{ .name = "Accept-Ranges", .value = "bytes" },
        .{ .name = "Content-Type", .value = mime },
    };
    const full_headers = base_headers ++ [_]std.http.Header{.{
        .name = "Content-Range",
        .value = if (partial) try std.fmt.bufPrint(&range_headers, "bytes {d}-{d}/{d}", .{ range.first, range.last, size }) else "",
    }};
    var body_buffer: [4096]u8 = undefined;
    const length = if (size == 0) 0 else range.last - range.first + 1;
    var body = try request.respondStreaming(&body_buffer, .{
        .content_length = length,
        .respond_options = .{
            .status = if (partial) .partial_content else .ok,
            .keep_alive = false,
            .extra_headers = if (partial) &full_headers else &base_headers,
        },
    });
    if (request.head.method == .HEAD) return body.http_protocol_output.flush();
    var remaining = length;
    var offset = range.first;
    var data: [64 * 1024]u8 = undefined;
    while (remaining > 0) {
        if (session.stopping.load(.acquire)) return;
        const count = try file.pread(data[0..@intCast(@min(data.len, remaining))], offset);
        if (count == 0) return error.EndOfStream;
        try body.writer.writeAll(data[0..count]);
        offset += count;
        remaining -= count;
    }
    try body.end();
}

test "preview ranges clamp endpoints and reject multiple or invalid ranges" {
    const expect = std.testing.expectEqual;
    try expect(@as(?Range, .{ .first = 4, .last = 9 }), parseRange("bytes=4-", 10));
    try expect(@as(?Range, .{ .first = 0, .last = 9 }), parseRange("bytes=0-99", 10));
    try expect(@as(?Range, .{ .first = 6, .last = 9 }), parseRange("bytes=-4", 10));
    try expect(@as(?Range, null), parseRange("bytes=10-", 10));
    try expect(@as(?Range, null), parseRange("bytes=-0", 10));
    try expect(@as(?Range, null), parseRange("bytes=0-1,4-9", 10));
}
