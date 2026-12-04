const std = @import("std");
const builtin = @import("builtin");
const windows = @import("windows.zig");

const Allocator = std.mem.Allocator;

pub const Programs = struct {
    yt_dlp: []const u8,
    ffmpeg: []const u8,
    deno: []const u8,
};

pub const BundledTools = struct {
    directory: []const u8,
    yt_dlp_version: ?[]const u8,

    pub fn find(self: BundledTools, allocator: Allocator, name: []const u8, stderr: *std.Io.Writer) ![]const u8 {
        const path = try std.fs.path.join(allocator, &.{ self.directory, name });
        if (isExecutable(path)) return path;
        allocator.free(path);
        try stderr.print("Allonsy's bundled {s} is missing. Reinstall Allonsy from the disk image.\n", .{name});
        return error.MissingBundledProgram;
    }
};

pub const Options = struct {
    output_dir: ?[]const u8 = null,
    format: ?[]const u8 = null,
    container: ?[]const u8 = null,
    audio_format: ?[]const u8 = null,
    playlist: bool = false,
    playlist_items: ?[]const u8 = null,
    subtitle_languages: ?[]const u8 = null,
    auto_subs: bool = false,
    thumbnail: bool = false,
    info_json: bool = false,
    section: ?[]const u8 = null,
    sections: []const []const u8 = &.{},
    rate_limit: ?[]const u8 = null,
    filename: ?[]const u8 = null,
    cookies_file: ?[]const u8 = null,
    cookies_browser: ?[]const u8 = null,
    headers: []const []const u8 = &.{},
    extractor_args: ?[]const u8 = null,
    postprocessor_args: ?[]const u8 = null,
    before_download: ?[]const u8 = null,
    after_download: ?[]const u8 = null,
    on_failure: ?[]const u8 = null,
    archive: ?[]const u8 = null,
    inspection: enum { none, formats, playlist, details } = .none,
};

pub const Capture = struct {
    log: *std.Io.Writer,
    results_path: []const u8,
    live: bool = true,
    stderr: ?*std.Io.Writer = null,
    control: ?Control = null,
    process_group_key: []const u8 = "",
};

pub const Interruption = enum { pause, cancel };

pub const Control = struct {
    context: *const anyopaque,
    read: *const fn (*const anyopaque) anyerror!?Interruption,
    applied: *?Interruption,
};

pub fn findPrograms(
    allocator: Allocator,
    env: *const std.process.EnvMap,
    home: []const u8,
    stderr: *std.Io.Writer,
) !Programs {
    return .{
        .yt_dlp = try findYtDlp(allocator, env, home, stderr),
        .ffmpeg = try findFfmpeg(allocator, env, stderr),
        .deno = try findDeno(allocator, env, stderr),
    };
}

pub fn findYtDlp(allocator: Allocator, env: *const std.process.EnvMap, home: []const u8, stderr: *std.Io.Writer) ![]const u8 {
    const installed = try std.fs.path.join(allocator, &.{ home, ".local", "bin", if (builtin.os.tag == .windows) "yt-dlp.exe" else "yt-dlp" });
    return requireProgram(allocator, "yt-dlp", &.{ installed, "/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp" }, env, stderr);
}

pub fn findDeno(allocator: Allocator, env: *const std.process.EnvMap, stderr: *std.Io.Writer) ![]const u8 {
    return requireProgram(allocator, "deno", &.{ "/opt/homebrew/bin/deno", "/usr/local/bin/deno" }, env, stderr);
}

pub fn findFfmpeg(allocator: Allocator, env: *const std.process.EnvMap, stderr: *std.Io.Writer) ![]const u8 {
    return requireProgram(allocator, "ffmpeg", &.{
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
    }, env, stderr);
}

pub fn findFfprobe(allocator: Allocator, env: *const std.process.EnvMap, stderr: *std.Io.Writer) ![]const u8 {
    return requireProgram(allocator, "ffprobe", &.{
        "/opt/homebrew/bin/ffprobe",
        "/usr/local/bin/ffprobe",
    }, env, stderr);
}

pub fn findPackageManager(allocator: Allocator, env: *const std.process.EnvMap) !?[]const u8 {
    if (builtin.os.tag == .macos) {
        return findExecutable(allocator, "brew", &.{ "/opt/homebrew/bin/brew", "/usr/local/bin/brew" }, null);
    }
    if (builtin.os.tag == .windows) {
        const local = env.get("LOCALAPPDATA") orelse return null;
        if (!std.fs.path.isAbsolute(local)) return null;
        const alias = try std.fs.path.join(allocator, &.{ local, "Microsoft", "WindowsApps", "winget.exe" });
        // App execution aliases are reparse points, so check for existence rather than file kind.
        std.fs.cwd().access(alias, .{}) catch return null;
        return alias;
    }
    return null;
}

fn requireProgram(
    allocator: Allocator,
    name: []const u8,
    preferred: []const []const u8,
    env: *const std.process.EnvMap,
    stderr: *std.Io.Writer,
) ![]const u8 {
    const path = env.get("PATH") orelse if (builtin.os.tag == .windows) "" else "/bin:/usr/bin";
    if (try findExecutable(allocator, name, preferred, path)) |executable| return executable;
    if (builtin.os.tag == .windows) {
        // WinGet links are available as soon as installation finishes, including
        // to an Allonsy process that inherited the previous PATH from Explorer.
        const roots = [_]?[]const u8{ env.get("LOCALAPPDATA"), env.get("ProgramFiles") };
        for (roots) |root| {
            const directory = root orelse continue;
            if (!std.fs.path.isAbsolute(directory)) continue;
            const executable = try std.fmt.allocPrint(allocator, "{s}\\Microsoft\\WinGet\\Links\\{s}.exe", .{ directory, name });
            if (isExecutable(executable)) return executable;
            allocator.free(executable);
        }
        // If WinGet cannot create a link, it adds the package directory to
        // persistent PATH. Read it without changing the running app's environment.
        for ([_]windows.RegistryPathScope{ .machine, .user }) |scope| {
            const current = try windows.registryPath(allocator, scope) orelse continue;
            defer allocator.free(current);
            if (try findExecutable(allocator, name, &.{}, current)) |executable| return executable;
        }
    }
    try stderr.print("Missing required program: {s}. {s}\n", .{
        name,
        if (builtin.os.tag == .macos) "Use Install download tools in the desktop app or run install.sh." else "Install it and rerun Allonsy.",
    });
    try stderr.flush();
    return error.MissingProgram;
}

fn findExecutable(
    allocator: Allocator,
    name: []const u8,
    fallbacks: []const []const u8,
    search_path: ?[]const u8,
) !?[]const u8 {
    // An explicit PATH tool remains selected when setup adds a system copy.
    // Relative entries retain their lower priority than known install paths.
    if (search_path) |path| {
        if (try findOnPath(allocator, name, path, true)) |executable| return executable;
    }
    for (fallbacks) |candidate| if (isExecutable(candidate)) return candidate;
    if (builtin.os.tag != .windows) {
        if (search_path) |path| return findOnPath(allocator, name, path, false);
    }
    return null;
}

fn findOnPath(allocator: Allocator, name: []const u8, path: []const u8, absolute: bool) !?[]const u8 {
    if (path.len == 0) return null;
    const executable_name = if (builtin.os.tag == .windows) try std.mem.concat(allocator, u8, &.{ name, ".exe" }) else name;
    defer if (builtin.os.tag == .windows) allocator.free(executable_name);
    var entries = std.mem.splitScalar(u8, path, std.fs.path.delimiter);
    while (entries.next()) |entry| {
        // An empty component denotes the working directory. Include the slash
        // so the child starts the selected executable without another PATH lookup.
        const directory = if (entry.len == 0) "." else entry;
        if (std.fs.path.isAbsolute(directory) != absolute) continue;
        const candidate = try std.fs.path.join(allocator, &.{ directory, executable_name });
        if (isExecutable(candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

fn isExecutable(path: []const u8) bool {
    const stat = std.fs.cwd().statFile(path) catch return false;
    if (stat.kind != .file) return false;
    if (builtin.os.tag == .windows) return true;
    std.posix.access(path, std.posix.X_OK) catch return false;
    return true;
}

pub fn isVideoId(source: []const u8) bool {
    if (source.len != 11) return false;
    for (source) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn normalizeSource(allocator: Allocator, source: []const u8) ![]const u8 {
    if (!isVideoId(source)) return source;
    return std.mem.concat(allocator, u8, &.{ "https://youtu.be/", source });
}

fn commandArgs(
    allocator: Allocator,
    programs: Programs,
    output_dir: []const u8,
    sources: []const []const u8,
    options: Options,
    results_path: ?[]const u8,
    child_env: *std.process.EnvMap,
) ![]const []const u8 {
    try validateOptions(options);
    const deno = try std.mem.concat(allocator, u8, &.{ "deno:", programs.deno });
    var argv: std.ArrayList([]const u8) = .empty;
    const playlist = options.playlist or options.playlist_items != null or options.inspection == .playlist;
    try argv.appendSlice(allocator, &.{
        programs.yt_dlp,
        "--ignore-config",
        "--no-plugin-dirs",
        if (playlist) "--yes-playlist" else "--no-playlist",
        "--ffmpeg-location",
        try expandedArg(child_env, "ALLONSY_YTDLP_FFMPEG_PATH", programs.ffmpeg),
        "--js-runtimes",
        deno,
    });
    // --no-playlist only disambiguates links to a video within a playlist.
    // A playlist-only link also needs a limit unless the user opted in.
    const default_items: ?[]const u8 = if (!playlist and (options.inspection == .none or options.inspection == .details)) "1" else null;
    if (options.playlist_items orelse default_items) |items| {
        try argv.appendSlice(allocator, &.{ "--playlist-items", items });
    }
    if (options.cookies_file) |file| try argv.appendSlice(allocator, &.{ "--cookies", try expandedArg(child_env, "ALLONSY_YTDLP_COOKIES_PATH", file) });
    if (options.cookies_browser) |browser| try argv.appendSlice(allocator, &.{ "--cookies-from-browser", browser });
    for (options.headers) |header| try argv.appendSlice(allocator, &.{ "--add-headers", header });
    if (options.extractor_args) |arguments| try argv.appendSlice(allocator, &.{ "--extractor-args", arguments });

    switch (options.inspection) {
        .none => try appendDownloadArgs(allocator, &argv, output_dir, options, results_path, child_env),
        .formats => try argv.appendSlice(allocator, &.{ "--simulate", "--list-formats" }),
        .playlist => try argv.appendSlice(allocator, &.{ "--simulate", "--flat-playlist", "--dump-json" }),
        .details => try argv.appendSlice(allocator, &.{ "--simulate", "--dump-single-json" }),
    }

    // Keep every source positional, even when it starts with a dash.
    try argv.append(allocator, "--");
    for (sources) |source| {
        try argv.append(allocator, try normalizeSource(allocator, source));
    }
    return argv.items;
}

fn appendDownloadArgs(
    allocator: Allocator,
    argv: *std.ArrayList([]const u8),
    output_dir: []const u8,
    options: Options,
    results_path: ?[]const u8,
    child_env: *std.process.EnvMap,
) !void {
    // yt-dlp treats the whole output path as a template, including the directory.
    const escaped_dir = try std.mem.replaceOwned(u8, allocator, output_dir, "%", "%%");
    defer allocator.free(escaped_dir);
    // Leave room for the ID, section, format-specific suffixes and .part.
    const default_filename = if (options.section != null or options.sections.len != 0)
        "%(title).110B [%(id).45B] [%(section_start)s-%(section_end)s].%(ext)s"
    else
        "%(title).150B [%(id).45B].%(ext)s";
    const output = try std.fs.path.join(allocator, &.{ escaped_dir, options.filename orelse default_filename });
    const container = options.container orelse "mkv";
    const default_format = if (options.audio_format != null)
        "bestaudio/best"
    else if (std.mem.eql(u8, container, "webm"))
        "bestvideo[ext=webm]+bestaudio[ext=webm]/best[ext=webm]"
    else
        "bestvideo+bestaudio/best";
    try argv.appendSlice(allocator, &.{
        "--continue",
        "--no-overwrites",
        "--no-post-overwrites",
        "--check-formats",
        "--embed-metadata",
        "--embed-chapters",
        "--format",
        options.format orelse default_format,
        "--output",
        try expandedArg(child_env, "ALLONSY_YTDLP_OUTPUT_TEMPLATE", output),
    });
    if (options.audio_format) |audio_format| {
        try argv.appendSlice(allocator, &.{ "--extract-audio", "--audio-format", audio_format });
    } else {
        try argv.appendSlice(allocator, &.{ "--merge-output-format", container, "--remux-video", container });
    }
    if (options.subtitle_languages) |languages| {
        try argv.appendSlice(allocator, &.{ "--write-subs", "--sub-langs", languages });
    }
    if (options.auto_subs) try argv.append(allocator, "--write-auto-subs");
    if (options.thumbnail) try argv.append(allocator, "--write-thumbnail");
    if (options.info_json) try argv.append(allocator, "--write-info-json");
    if (options.section) |section| try argv.appendSlice(allocator, &.{ "--download-sections", section });
    for (options.sections) |section| try argv.appendSlice(allocator, &.{ "--download-sections", section });
    if (options.rate_limit) |rate| try argv.appendSlice(allocator, &.{ "--limit-rate", rate });
    if (options.postprocessor_args) |arguments| try argv.appendSlice(allocator, &.{ "--postprocessor-args", arguments });
    if (options.archive) |archive| {
        try argv.appendSlice(allocator, &.{ "--download-archive", try expandedArg(child_env, "ALLONSY_YTDLP_ARCHIVE_PATH", archive) });
    }
    if (results_path) |path| {
        const escaped_path = try std.mem.replaceOwned(u8, allocator, path, "%", "%%");
        try argv.appendSlice(allocator, &.{
            "--no-simulate",   "--progress",              "--newline",
            "--print-to-file", "after_move:%(filepath)j", try expandedArg(child_env, "ALLONSY_YTDLP_RESULTS_TEMPLATE", escaped_path),
        });
    }
}

pub fn validateOptions(options: Options) !void {
    if (options.filename) |filename| {
        if (std.mem.indexOfAny(u8, filename, "/\\\x00\r\n") != null or
            !std.mem.endsWith(u8, filename, ".%(ext)s")) return error.InvalidFilenameTemplate;
        if (options.sections.len > 1 and std.mem.indexOf(u8, filename, "%(section_start)") == null and
            std.mem.indexOf(u8, filename, "%(section_end)") == null) return error.MissingClipInTemplate;
    }
    if (options.cookies_file != null and options.cookies_browser != null) return error.MultipleCookieSources;
    for (options.headers) |header| {
        const name_end = std.mem.indexOfScalar(u8, header, ':') orelse return error.InvalidRequestHeader;
        if (name_end == 0 or std.mem.indexOfAny(u8, header, "\x00\r\n") != null) return error.InvalidRequestHeader;
        for (header[0..name_end]) |character| {
            if (!std.ascii.isAlphanumeric(character) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", character) == null)
                return error.InvalidRequestHeader;
        }
    }
}

fn expandedArg(child_env: *std.process.EnvMap, comptime name: []const u8, value: []const u8) ![]const u8 {
    // yt-dlp expands environment variables in paths. Expansion is single-pass,
    // so supplying a path as a value keeps literal dollar signs intact.
    if (std.mem.indexOfAny(u8, value, if (builtin.os.tag == .windows) "$%" else "$") == null) return value;
    try child_env.put(name, value);
    return "${" ++ name ++ "}";
}

fn childEnvironment(allocator: Allocator, env: *const std.process.EnvMap, browser_cookies: bool) !std.process.EnvMap {
    const allowed = [_][]const u8{
        "HOME",               "PATH",           "TMPDIR",     "TMP",
        "TEMP",               "LANG",           "LC_ALL",     "SSL_CERT_FILE",
        "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE", "HTTP_PROXY", "HTTPS_PROXY",
        "ALL_PROXY",          "NO_PROXY",       "http_proxy", "https_proxy",
        "all_proxy",          "no_proxy",
    };
    var filtered = std.process.EnvMap.init(allocator);
    errdefer filtered.deinit();
    for (allowed) |key| {
        if (env.get(key)) |value| try filtered.put(key, value);
    }
    if (builtin.os.tag == .windows) {
        for ([_][]const u8{ "SystemRoot", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "HOMEDRIVE", "HOMEPATH" }) |key| {
            if (env.get(key)) |value| try filtered.put(key, value);
        }
    }
    if (builtin.os.tag == .linux and browser_cookies) {
        const browser_context = [_][]const u8{
            "XDG_CONFIG_HOME",          "XDG_CURRENT_DESKTOP", "DESKTOP_SESSION",          "KDE_SESSION_VERSION",
            "GNOME_DESKTOP_SESSION_ID", "XDG_RUNTIME_DIR",     "DBUS_SESSION_BUS_ADDRESS",
        };
        for (browser_context) |key| {
            if (env.get(key)) |value| try filtered.put(key, value);
        }
    }
    return filtered;
}

pub fn inspect(allocator: Allocator, env: *const std.process.EnvMap, programs: Programs, source: []const u8, options: Options) !std.process.Child.RunResult {
    var child_env = try childEnvironment(allocator, env, options.cookies_browser != null);
    defer child_env.deinit();
    const argv = try commandArgs(allocator, programs, "", &.{source}, options, null, &child_env);
    const limit = 16 * 1024 * 1024;
    if (builtin.os.tag == .windows) {
        var child = std.process.Child.init(argv, allocator);
        child.env_map = &child_env;
        child.create_no_window = true;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        var stdout: std.ArrayList(u8) = .empty;
        defer stdout.deinit(allocator);
        var stderr: std.ArrayList(u8) = .empty;
        defer stderr.deinit(allocator);
        try child.spawn();
        child.collectOutput(allocator, &stdout, &stderr, limit) catch |err| {
            _ = child.kill() catch {};
            return err;
        };
        const term = try child.wait();
        const stdout_bytes = try stdout.toOwnedSlice(allocator);
        errdefer allocator.free(stdout_bytes);
        return .{
            .term = term,
            .stdout = stdout_bytes,
            .stderr = try stderr.toOwnedSlice(allocator),
        };
    }
    return std.process.Child.run(.{ .allocator = allocator, .argv = argv, .env_map = &child_env, .max_output_bytes = limit });
}

pub const media_probe_timeout = 15 * std.time.ns_per_s;

pub fn probeMedia(allocator: Allocator, env: *const std.process.EnvMap, bundled: ?BundledTools, stderr: *std.Io.Writer, path: []const u8, timeout: u64) ![]u8 {
    const ffprobe = if (bundled) |tools| try tools.find(allocator, "ffprobe", stderr) else try findFfprobe(allocator, env, stderr);
    return collectMedia(allocator, env, &.{
        ffprobe,                                                                                                                                                                                                                         "-v",   "error",             "-max_alloc",        "134217728",
        "-protocol_whitelist",                                                                                                                                                                                                           "file", "-format_whitelist", local_media_formats, "-show_entries",
        "format=format_name,duration,bit_rate:format_tags=title,artist,album,genre,date:stream=index,codec_type,codec_name,width,height,sample_rate,channels:stream_tags=language,title:chapter=start_time,end_time:chapter_tags=title", "-of",  "json",              "-i",                path,
    }, 2 * 1024 * 1024, timeout);
}

const local_media_formats = "matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,avi,asf,mpeg,mpegts,flv,ogg,mp3,wav,flac,aac,aiff,ape,amr,ac3,dsf,tta,wv";

pub const H264Encoder = struct {
    name: []const u8,
    device: []const []const u8 = &.{},
    options: []const []const u8,
    format: []const u8 = "format=nv12",

    pub fn arguments(self: H264Encoder, allocator: Allocator, scaling: ?[]const u8) ![]const []const u8 {
        const filter = if (scaling) |scale|
            try std.mem.concat(allocator, u8, &.{ scale, ",", self.format })
        else
            self.format;
        return std.mem.concat(allocator, []const u8, &.{ &.{ "-c:v", self.name, "-vf", filter }, self.options });
    }
};

const videotoolbox: H264Encoder = .{
    .name = "h264_videotoolbox",
    .options = &.{ "-allow_sw", "0", "-q:v", "65" },
    .format = "format=yuv420p",
};
const nvenc: H264Encoder = .{ .name = "h264_nvenc", .options = &.{ "-rc", "vbr", "-cq", "23", "-b:v", "0" } };
const qsv: H264Encoder = .{ .name = "h264_qsv", .options = &.{ "-global_quality", "23" } };
const amf: H264Encoder = .{ .name = "h264_amf", .options = &.{ "-rc", "cqp", "-qp_i", "21", "-qp_p", "23" } };
const vaapi: H264Encoder = .{
    .name = "h264_vaapi",
    .device = &.{ "-vaapi_device", "/dev/dri/renderD128" },
    .options = &.{ "-rc_mode", "CQP", "-qp", "23" },
    .format = "format=nv12,hwupload",
};

/// A compiled-in encoder can still lack an accessible device or driver. Require
/// a successful small encode before giving it the user's media.
pub fn detectH264Encoder(allocator: Allocator, env: *const std.process.EnvMap, ffmpeg: []const u8) ?H264Encoder {
    const candidates: []const H264Encoder = switch (builtin.os.tag) {
        .macos => &.{videotoolbox},
        .windows => &.{ nvenc, qsv, amf },
        .linux => &.{ nvenc, vaapi, qsv, amf },
        else => return null,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const seconds = std.time.ns_per_s;
    const budget = 4 * seconds;
    var timer = std.time.Timer.start() catch return null;
    const list = collectMedia(scratch, env, &.{ ffmpeg, "-hide_banner", "-encoders" }, 64 * 1024, seconds) catch return null;
    for (candidates) |encoder| {
        if (!listsVideoEncoder(list, encoder.name)) continue;
        const remaining = budget -| timer.read();
        if (remaining == 0) return null;
        const options = encoder.arguments(scratch, null) catch return null;
        const args = std.mem.concat(scratch, []const u8, &.{
            &.{ ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin" },
            encoder.device,
            &.{ "-f", "lavfi", "-i", "color=size=128x128:rate=24", "-frames:v", "1" },
            options,
            &.{ "-f", "null", "-" },
        }) catch return null;
        _ = collectMedia(scratch, env, args, 1024, @min(seconds, remaining)) catch continue;
        return encoder;
    }
    return null;
}

fn listsVideoEncoder(list: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const kind = fields.next() orelse continue;
        if (!std.mem.startsWith(u8, kind, "V")) continue;
        if (std.mem.eql(u8, fields.next() orelse continue, name)) return true;
    }
    return false;
}

test "hardware encoding matches exact video encoder names and compatible conversion inputs" {
    const list = "Encoders:\r\n V....D libx264 (codec h264)\r\n V..... h264_nvenc_other\r\n A..... h264_vaapi\r\n V..... h264_qsv Intel\r\n";
    try std.testing.expect(listsVideoEncoder(list, "h264_qsv"));
    try std.testing.expect(!listsVideoEncoder(list, "h264_nvenc"));
    try std.testing.expect(!listsVideoEncoder(list, "h264_vaapi"));
    try std.testing.expect(isStandardH264Input("yuv420p\r\nyuv420p\r\n"));
    try std.testing.expect(!isStandardH264Input("yuv420p\nyuv420p10le\n"));
    try std.testing.expect(!isStandardH264Input(""));
}

test "an advertised GPU can fail detection without blocking software conversion" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const script =
        \\#!/bin/sh
        \\case " $* " in
        \\  *' -encoders '*) printf ' V..... h264_videotoolbox\n V..... h264_nvenc\n' ;;
        \\  *) test "${LANG:-}" = 'C' ;;
        \\esac
    ;
    try fixture.dir.writeFile(.{ .sub_path = "ffmpeg", .data = script });
    const file = try fixture.dir.openFile("ffmpeg", .{});
    defer file.close();
    try file.chmod(0o755);
    const executable = try fixture.dir.realpathAlloc(allocator, "ffmpeg");
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    try std.testing.expect(detectH264Encoder(allocator, &env, executable) == null);
    try env.put("LANG", "C");
    const selected = detectH264Encoder(allocator, &env, executable) orelse return error.EncoderNotDetected;
    try std.testing.expectEqualStrings(if (builtin.os.tag == .macos) videotoolbox.name else nvenc.name, selected.name);
}

pub fn convertMp4(parent_allocator: Allocator, env: *const std.process.EnvMap, bundled: ?BundledTools, ffmpeg: []const u8, source: []const u8, destination: []const u8) !u8 {
    var arena = std.heap.ArenaAllocator.init(parent_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var random: [16]u8 = undefined;
    std.crypto.random.bytes(&random);
    const name = ".allonsy-convert-" ++ std.fmt.bytesToHex(random, .lower);
    const folder = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(destination) orelse return error.InvalidOutputPath, name });
    if (builtin.os.tag == .windows) try std.fs.makeDirAbsolute(folder) else try std.posix.mkdir(folder, 0o700);
    defer std.fs.deleteTreeAbsolute(folder) catch {};
    const temporary = try std.fs.path.join(allocator, &.{ folder, std.fs.path.basename(destination) });

    if (!(tryHardwareConversion(allocator, env, bundled, ffmpeg, source, temporary) catch false)) {
        // FFmpeg can leave a partial file before reporting a hardware failure.
        std.fs.deleteFileAbsolute(temporary) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        var child = std.process.Child.init(&.{ ffmpeg, "-nostdin", "-n", "-i", source, temporary }, allocator);
        child.env_map = env;
        if (builtin.os.tag == .windows) child.create_no_window = true;
        const status = exitCode(try child.spawnAndWait());
        if (status != 0) return status;
    }

    if (!hasConvertedFile(temporary)) return error.ConversionOutputMissing;
    publishConversion(temporary, destination) catch |err| {
        if (err == error.PathAlreadyExists) return err;
        return error.ConversionPublishFailed;
    };
    return 0;
}

fn tryHardwareConversion(allocator: Allocator, env: *const std.process.EnvMap, bundled: ?BundledTools, ffmpeg: []const u8, source: []const u8, temporary: []const u8) !bool {
    const encoder = detectH264Encoder(allocator, env, ffmpeg) orelse return false;
    var diagnostics: std.Io.Writer.Discarding = .init(&.{});
    const ffprobe = (if (bundled) |tools| tools.find(allocator, "ffprobe", &diagnostics.writer) else findFfprobe(allocator, env, &diagnostics.writer)) catch return false;
    const formats = collectMedia(allocator, env, &.{
        ffprobe, "-v",      "error", "-protocol_whitelist", "file", "-select_streams", "V", "-show_entries", "stream=pix_fmt",
        "-of",   "csv=p=0", "-i",    source,
    }, 1024, 3 * std.time.ns_per_s) catch return false;
    // H.264 hardware settings below preserve the common 8-bit video format.
    // Keep FFmpeg's normal conversion for other pixel formats and audio files.
    if (!isStandardH264Input(formats)) return false;
    return runHardwareConversion(allocator, env, encoder, ffmpeg, source, temporary);
}

fn runHardwareConversion(allocator: Allocator, env: *const std.process.EnvMap, encoder: H264Encoder, ffmpeg: []const u8, source: []const u8, temporary: []const u8) !bool {
    const options = try encoder.arguments(allocator, null);
    const args = try std.mem.concat(allocator, []const u8, &.{
        &.{ ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-n" },
        encoder.device,
        &.{ "-protocol_whitelist", "file,pipe", "-i", source },
        options,
        &.{temporary},
    });
    var diagnostics: std.Io.Writer.Discarding = .init(&.{});
    const status = runHook(allocator, env, args, &diagnostics.writer, .{ .log = &diagnostics.writer, .results_path = "", .live = false }) catch return false;
    return status == 0 and hasConvertedFile(temporary);
}

fn hasConvertedFile(temporary: []const u8) bool {
    const result = std.fs.cwd().statFile(temporary) catch return false;
    return result.kind == .file and result.size != 0;
}

fn isStandardH264Input(formats: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, formats, "\r\n");
    if (!std.mem.eql(u8, lines.next() orelse return false, "yuv420p")) return false;
    while (lines.next()) |line| {
        if (!std.mem.eql(u8, line, "yuv420p")) return false;
    }
    return true;
}

extern "c" fn renamex_np(old: [*:0]const u8, new: [*:0]const u8, flags: c_uint) c_int;

fn publishConversion(temporary: []const u8, destination: []const u8) !void {
    // Publish the finished encode atomically. A competing conversion or another
    // program can create the destination after the initial existence check.
    if (builtin.os.tag == .windows) {
        const win = std.os.windows;
        const source = try win.sliceToPrefixedFileW(null, temporary);
        const target = try win.sliceToPrefixedFileW(null, destination);
        if (win.kernel32.MoveFileExW(source.span().ptr, target.span().ptr, 0) != 0) return;
        return switch (win.GetLastError()) {
            .FILE_EXISTS, .ALREADY_EXISTS => error.PathAlreadyExists,
            .NOT_SUPPORTED, .INVALID_FUNCTION, .NOT_SAME_DEVICE => copyConversionExclusively(temporary, destination),
            .ACCESS_DENIED => if (std.fs.cwd().statFile(destination)) |_| error.PathAlreadyExists else |_| error.ConversionPublishFailed,
            else => error.ConversionPublishFailed,
        };
    }
    const source = try std.posix.toPosixPath(temporary);
    const target = try std.posix.toPosixPath(destination);
    const status: std.posix.E = switch (builtin.os.tag) {
        .macos => std.posix.errno(renamex_np(&source, &target, 0x00000004)), // RENAME_EXCL
        .linux => blk: {
            const linux = std.os.linux;
            break :blk linux.E.init(linux.renameat2(linux.AT.FDCWD, &source, linux.AT.FDCWD, &target, 1)); // RENAME_NOREPLACE
        },
        else => .NOSYS,
    };
    switch (status) {
        .SUCCESS => return,
        .EXIST, .ISDIR, .NOTEMPTY => return error.PathAlreadyExists,
        .INVAL, .NOSYS, .OPNOTSUPP, .XDEV => try publishConversionWithoutRename(&source, &target),
        else => return error.ConversionPublishFailed,
    }
}

fn publishConversionWithoutRename(source: [*:0]const u8, target: [*:0]const u8) !void {
    // A hard link is also atomic and does not overwrite the destination. The
    // caller's staging cleanup removes the original name after publication.
    switch (std.posix.errno(std.c.link(source, target))) {
        .SUCCESS => return,
        .EXIST => return error.PathAlreadyExists,
        .PERM, .INVAL, .MLINK, .OPNOTSUPP, .NOSYS, .XDEV => try copyConversionExclusively(std.mem.span(source), std.mem.span(target)),
        else => return error.ConversionPublishFailed,
    }
}

fn copyConversionExclusively(temporary: []const u8, destination: []const u8) !void {
    const source = try std.fs.openFileAbsolute(temporary, .{});
    defer source.close();
    const info = try source.stat();
    const output = try std.fs.createFileAbsolute(destination, .{ .exclusive = true, .mode = info.mode, .read = builtin.os.tag == .windows });
    defer output.close();
    errdefer discardFailedConversionCopy(output, destination);
    var remaining = info.size;
    var buffer: [64 * 1024]u8 = undefined;
    while (remaining > 0) {
        const count = try source.read(buffer[0..@min(remaining, buffer.len)]);
        if (count == 0) return error.ConversionOutputMissing;
        try output.writeAll(buffer[0..count]);
        remaining -= count;
    }
    // Network filesystems can report delayed write errors only when flushed.
    try output.sync();
}

fn discardFailedConversionCopy(output: std.fs.File, destination: []const u8) void {
    // Some filesystems assign a new identity when the first data clusters are
    // allocated. Compare after the failure while the original handle is open.
    if (builtin.os.tag == .windows) {
        const opened = output.stat() catch return;
        const named = std.fs.cwd().statFile(destination) catch return;
        if (opened.inode == 0 or opened.inode != named.inode or opened.size != named.size or named.kind != .file) return;
    } else {
        const opened = std.posix.fstat(output.handle) catch return;
        const named = std.posix.fstatat(std.posix.AT.FDCWD, destination, std.posix.AT.SYMLINK_NOFOLLOW) catch return;
        if (opened.ino == 0 or opened.ino != named.ino or opened.dev != named.dev) return;
    }
    std.fs.deleteFileAbsolute(destination) catch {};
}

test "MP4 copy rollback leaves a replacement destination untouched" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const directory = try fixture.dir.realpathAlloc(allocator, ".");
    const destination = try std.fs.path.join(allocator, &.{ directory, "target.mp4" });
    const moved = try std.fs.path.join(allocator, &.{ directory, "moved.mp4" });
    const output = try fixture.dir.createFile("target.mp4", .{ .exclusive = true });
    defer output.close();
    try output.writeAll("Partial output");
    try fixture.dir.rename("target.mp4", "moved.mp4");
    try fixture.dir.writeFile(.{ .sub_path = "target.mp4", .data = "Existing replacement" });

    discardFailedConversionCopy(output, destination);
    try std.testing.expectEqualStrings("Existing replacement", try fixture.dir.readFileAlloc(allocator, "target.mp4", 64));
    discardFailedConversionCopy(output, moved);
    try std.testing.expectError(error.FileNotFound, fixture.dir.statFile("moved.mp4"));
}

test "MP4 publish fallbacks preserve complete output without overwriting" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const directory = try fixture.dir.realpathAlloc(allocator, ".");
    const temporary = try std.fs.path.join(allocator, &.{ directory, "staged.mp4" });
    const linked = try std.fs.path.join(allocator, &.{ directory, "linked.mp4" });
    const copied = try std.fs.path.join(allocator, &.{ directory, "copied.mp4" });
    const staged = "Video contents";
    try fixture.dir.writeFile(.{ .sub_path = "staged.mp4", .data = staged });

    const source = try std.posix.toPosixPath(temporary);
    const target = try std.posix.toPosixPath(linked);
    try publishConversionWithoutRename(&source, &target);
    try std.testing.expectEqualStrings(staged, try fixture.dir.readFileAlloc(allocator, "linked.mp4", 64));
    try std.testing.expectError(error.PathAlreadyExists, publishConversionWithoutRename(&source, &target));

    try copyConversionExclusively(temporary, copied);
    try std.testing.expectEqualStrings(staged, try fixture.dir.readFileAlloc(allocator, "copied.mp4", 64));
    try std.testing.expectError(error.PathAlreadyExists, copyConversionExclusively(temporary, copied));
    try std.testing.expectEqualStrings(staged, try fixture.dir.readFileAlloc(allocator, "staged.mp4", 64));
}

test "a failed MP4 conversion leaves the filename available for retry" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = std.testing.tmpDir(.{ .iterate = true });
    defer fixture.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const script =
        \\#!/bin/sh
        \\case " $* " in
        \\  *' -encoders '*) printf ' V..... h264_videotoolbox\n V..... h264_nvenc\n'; exit 0 ;;
        \\  *' -f null '*) exit 0 ;;
        \\esac
        \\for output; do :; done
        \\case "$output" in */.allonsy-convert-*/output.mp4) ;; *) exit 20 ;; esac
        \\case " $* " in
        \\  *' -c:v h264_'*) printf 'Attempted' > "$HOME/hardware-attempted"; printf 'Partial hardware output' > "$output"; exit 19 ;;
        \\esac
        \\if test -e "$output"; then exit 21; fi
        \\printf 'Encoded' > "$output"
        \\if test "${LANG:-}" != 'C'; then exit 18; fi
    ;
    try fixture.dir.writeFile(.{ .sub_path = "ffmpeg", .data = script });
    try fixture.dir.writeFile(.{ .sub_path = "ffprobe", .data = "#!/bin/sh\nprintf 'yuv420p\\n'\n" });
    const file = try fixture.dir.openFile("ffmpeg", .{});
    defer file.close();
    try file.chmod(0o755);
    const probe = try fixture.dir.openFile("ffprobe", .{});
    defer probe.close();
    try probe.chmod(0o755);
    const executable = try fixture.dir.realpathAlloc(allocator, "ffmpeg");
    const directory = try fixture.dir.realpathAlloc(allocator, ".");
    const output = try std.fs.path.join(allocator, &.{ directory, "output.mp4" });
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    try env.put("PATH", directory);
    try env.put("HOME", directory);

    try std.testing.expectEqual(@as(u8, 18), try convertMp4(allocator, &env, null, executable, "input.mkv", output));
    try std.testing.expectEqualStrings("Attempted", try fixture.dir.readFileAlloc(allocator, "hardware-attempted", 64));
    try std.testing.expectError(error.FileNotFound, fixture.dir.statFile("output.mp4"));
    try env.put("LANG", "C");
    try std.testing.expectEqual(@as(u8, 0), try convertMp4(allocator, &env, null, executable, "input.mkv", output));
    try std.testing.expectEqualStrings("Encoded", try fixture.dir.readFileAlloc(allocator, "output.mp4", 64));
    try fixture.dir.writeFile(.{ .sub_path = "output.mp4", .data = "Existing output" });
    try std.testing.expectError(error.PathAlreadyExists, convertMp4(allocator, &env, null, executable, "input.mkv", output));
    try std.testing.expectEqualStrings("Existing output", try fixture.dir.readFileAlloc(allocator, "output.mp4", 64));

    var entries = fixture.dir.iterate();
    while (try entries.next()) |entry| try std.testing.expect(entry.kind == .file);
}

pub fn extractSubtitle(allocator: Allocator, env: *const std.process.EnvMap, ffmpeg: []const u8, path: []const u8, stream: u32, timeout: u64) ![]u8 {
    var buffer: [32]u8 = undefined;
    const mapping = try std.fmt.bufPrint(&buffer, "0:{d}", .{stream});
    return collectMedia(allocator, env, &.{
        ffmpeg,                "-v",        "error",             "-nostdin",          "-max_alloc", "134217728",
        "-protocol_whitelist", "file,pipe", "-format_whitelist", local_media_formats, "-i",         path,
        "-map",                mapping,     "-c:s",              "webvtt",            "-f",         "webvtt",
        "pipe:1",
    }, 4 * 1024 * 1024, timeout);
}

fn collectMedia(allocator: Allocator, env: *const std.process.EnvMap, args: []const []const u8, limit: usize, timeout: u64) ![]u8 {
    const Deadline = struct {
        timer: std.time.Timer,
        timeout: u64,

        fn read(context: *const anyopaque) !?Interruption {
            const self: *const @This() = @ptrCast(@alignCast(context));
            var timer = self.timer;
            return if (timer.read() >= self.timeout) .cancel else null;
        }
    };
    const buffer = try allocator.alloc(u8, limit);
    defer allocator.free(buffer);
    var output = std.Io.Writer.fixed(buffer);
    var diagnostics: std.Io.Writer.Discarding = .init(&.{});
    const deadline: Deadline = .{ .timer = try std.time.Timer.start(), .timeout = timeout };
    var stopped: ?Interruption = null;
    var key: [16]u8 = undefined;
    std.crypto.random.bytes(&key);
    const process_group = std.fmt.bytesToHex(key, .lower);
    const status = try runHook(allocator, env, args, &output, .{
        .log = &diagnostics.writer,
        .stderr = &diagnostics.writer,
        .results_path = "",
        .process_group_key = &process_group,
        .control = .{ .context = &deadline, .read = Deadline.read, .applied = &stopped },
    });
    if (status != 0 or stopped != null) return error.MediaProbeFailed;
    return allocator.dupe(u8, output.buffered());
}

pub fn run(
    allocator: Allocator,
    env: *const std.process.EnvMap,
    programs: Programs,
    output_dir: []const u8,
    sources: []const []const u8,
    options: Options,
    stdout: *std.Io.Writer,
    capture: ?Capture,
) !u8 {
    var child_env = try childEnvironment(allocator, env, options.cookies_browser != null);
    defer child_env.deinit();
    const results_path = if (capture) |destination| destination.results_path else null;
    const argv = try commandArgs(allocator, programs, output_dir, sources, options, results_path, &child_env);

    if (options.inspection == .none and (capture == null or capture.?.live)) {
        if (options.format == null and options.audio_format == null) {
            try stdout.print("Allons-y! Saving maximum-quality media to {s}\n", .{output_dir});
        } else {
            try stdout.print("Allons-y! Saving media to {s}\n", .{output_dir});
        }
        try stdout.flush();
    }

    var child = std.process.Child.init(argv, allocator);
    child.env_map = &child_env;
    if (builtin.os.tag == .windows) child.create_no_window = true;
    const term = if (capture) |destination|
        try runCaptured(&child, stdout, destination)
    else
        try child.spawnAndWait();
    return exitCode(term);
}

pub fn runHook(allocator: Allocator, env: *const std.process.EnvMap, argv: []const []const u8, stdout: *std.Io.Writer, capture: Capture) !u8 {
    var child_env = try childEnvironment(allocator, env, false);
    defer child_env.deinit();
    try child_env.put("ALLONSY_RESULTS", capture.results_path);
    var child = std.process.Child.init(argv, allocator);
    child.env_map = &child_env;
    if (builtin.os.tag == .windows) child.create_no_window = true;
    return exitCode(try runCaptured(&child, stdout, capture));
}

fn exitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .Exited => |status| status,
        .Signal => |signal| @intCast(@min(255, 128 + signal)),
        .Stopped, .Unknown => 1,
    };
}

fn runCaptured(child: *std.process.Child, stdout: *std.Io.Writer, capture: Capture) !std.process.Child.Term {
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    var process_job: if (builtin.os.tag == .windows) ?windows.ProcessJob else void = if (builtin.os.tag == .windows) null else {};
    defer if (builtin.os.tag == .windows) {
        if (process_job) |job| job.close();
    };
    if (capture.control != null) {
        child.stdin_behavior = .Ignore;
        if (builtin.os.tag == .windows) {
            process_job = try windows.ProcessJob.init(child.allocator, capture.process_group_key);
            child.start_suspended = true;
        } else child.pgid = 0;
    }
    try child.spawn();
    errdefer {
        if (builtin.os.tag != .windows and capture.control != null) signalGroup(child.id, std.posix.SIG.KILL) catch {};
        _ = child.kill() catch {};
    }
    try child.waitForSpawn();
    if (builtin.os.tag == .windows) {
        if (process_job) |job| try job.attachAndStart(child.*);
    }

    const Streams = enum { stdout, stderr };
    var poller = std.Io.poll(child.allocator, Streams, .{
        .stdout = child.stdout.?,
        .stderr = child.stderr.?,
    });
    defer poller.deinit();
    const interval = 250 * std.time.ns_per_ms;
    var timer = try std.time.Timer.start();
    var next_check: u64 = 0;
    var kill_at: ?u64 = null;
    var streams_open = true;
    var reported_control_error = false;
    while (true) {
        if (capture.control) |control| {
            const elapsed = timer.read();
            if (control.applied.* == null and elapsed >= next_check) {
                next_check = elapsed + interval;
                const action = control.read(control.context) catch |err| blk: {
                    if (!reported_control_error) {
                        try capture.log.print("allonsy: could not check for queue controls: {s}\n", .{@errorName(err)});
                        try capture.log.flush();
                        reported_control_error = true;
                    }
                    break :blk null;
                };
                if (action) |requested| {
                    if (builtin.os.tag == .windows) {
                        try process_job.?.terminate();
                    } else {
                        try signalGroup(child.id, std.posix.SIG.INT);
                        kill_at = elapsed + std.time.ns_per_s;
                    }
                    control.applied.* = requested;
                }
            }
            if (builtin.os.tag != .windows) {
                if (kill_at) |deadline| {
                    if (elapsed >= deadline) {
                        try signalGroup(child.id, std.posix.SIG.KILL);
                        kill_at = null;
                    }
                }
            }
            if (!streams_open) {
                // A child can close its pipes and continue running. Keep handling
                // requests until it exits, and keep its ID reserved while stopping the group.
                if (builtin.os.tag == .windows) {
                    if (try windows.ProcessJob.exited(child.*)) {
                        try process_job.?.terminate();
                        return child.wait();
                    }
                } else if (kill_at == null) {
                    const result = std.posix.waitpid(child.id, std.posix.W.NOHANG);
                    if (result.pid != 0) {
                        child.stdout.?.close();
                        child.stderr.?.close();
                        return if (std.posix.W.IFEXITED(result.status))
                            .{ .Exited = std.posix.W.EXITSTATUS(result.status) }
                        else if (std.posix.W.IFSIGNALED(result.status))
                            .{ .Signal = std.posix.W.TERMSIG(result.status) }
                        else
                            .{ .Unknown = result.status };
                    }
                }
                std.Thread.sleep(interval);
                continue;
            }
            streams_open = try poller.pollTimeout(interval);
        } else {
            streams_open = try poller.poll();
        }
        for ([_]Streams{ .stdout, .stderr }) |stream| {
            const reader = poller.reader(stream);
            const bytes = reader.buffered();
            try capture.log.writeAll(bytes);
            if (capture.live) {
                const terminal = if (stream == .stderr) capture.stderr orelse stdout else stdout;
                try terminal.writeAll(bytes);
                try terminal.flush();
            }
            reader.tossBuffered();
        }
        try capture.log.flush();
        if (!streams_open and capture.control == null) return child.wait();
    }
}

fn signalGroup(pid: std.posix.pid_t, signal: u8) !void {
    std.posix.kill(-pid, signal) catch |err| switch (err) {
        error.ProcessNotFound => {},
        else => return err,
    };
}

test "capture stops a silent downloader even when it closes both pipes" {
    const Context = struct {
        timer: *std.time.Timer,

        fn read(opaque_context: *const anyopaque) !?Interruption {
            const context: *const @This() = @ptrCast(@alignCast(opaque_context));
            return if (context.timer.read() >= 100 * std.time.ns_per_ms) .pause else null;
        }
    };
    for ([_][]const u8{
        "trap '' INT; sleep 10 & wait",
        "trap '' INT; exec 1>&- 2>&-; sleep 10 & wait",
    }) |script| {
        var timer = try std.time.Timer.start();
        const context: Context = .{ .timer = &timer };
        var applied: ?Interruption = null;
        var sink: std.Io.Writer.Discarding = .init(&.{});
        var child = std.process.Child.init(&.{ "/bin/sh", "-c", script }, std.testing.allocator);
        const term = try runCaptured(&child, &sink.writer, .{
            .log = &sink.writer,
            .results_path = "unused",
            .control = .{ .context = &context, .read = Context.read, .applied = &applied },
        });
        try std.testing.expectEqual(@as(?Interruption, .pause), applied);
        try std.testing.expectEqual(std.process.Child.Term{ .Signal = std.posix.SIG.KILL }, term);
        try std.testing.expect(timer.read() < 8 * std.time.ns_per_s);
    }
}

test "executable lookup preserves an explicit PATH tool and keeps known fallbacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const temp_path = try temp.dir.realpathAlloc(allocator, ".");

    var preferred = try temp.dir.createFile("preferred", .{});
    defer preferred.close();
    try preferred.chmod(0o755);
    var fallback = try temp.dir.createFile("tool", .{});
    defer fallback.close();
    try fallback.chmod(0o755);

    const preferred_path = try std.fs.path.join(allocator, &.{ temp_path, "preferred" });
    const fallback_path = try std.fs.path.join(allocator, &.{ temp_path, "tool" });
    try std.testing.expectEqualStrings(fallback_path, (try findExecutable(allocator, "tool", &.{preferred_path}, temp_path)).?);
    try std.testing.expectEqualStrings(preferred_path, (try findExecutable(allocator, "tool", &.{preferred_path}, null)).?);
    try std.testing.expectEqualStrings(preferred_path, (try findExecutable(allocator, "tool", &.{preferred_path}, ".")).?);
    try preferred.chmod(0o644);
    try std.testing.expect(try findExecutable(allocator, "tool", &.{preferred_path}, null) == null);
    try std.testing.expectEqualStrings(fallback_path, (try findExecutable(allocator, "tool", &.{preferred_path}, temp_path)).?);
}

test "download arguments preserve streams and keep all sources positional" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const expected = [_][]const u8{
        "/tools/yt-dlp",
        "--ignore-config",
        "--no-plugin-dirs",
        "--no-playlist",
        "--ffmpeg-location",
        "/tools/ffmpeg",
        "--js-runtimes",
        "deno:/tools/deno",
        "--playlist-items",
        "1",
        "--continue",
        "--no-overwrites",
        "--no-post-overwrites",
        "--check-formats",
        "--embed-metadata",
        "--embed-chapters",
        "--format",
        "bestvideo+bestaudio/best",
        "--output",
        "/test dir/90%%/%(title).150B [%(id).45B].%(ext)s",
        "--merge-output-format",
        "mkv",
        "--remux-video",
        "mkv",
        "--",
        "https://youtu.be/-ABCDEFGHIJ",
        "https://youtu.be/hHAziowW_Vg",
        "https://youtu.be/dQw4w9WgXcQ",
        "--example-flag with a space",
        "ABCDEFGHIJ!",
    };
    const programs: Programs = .{ .yt_dlp = "/tools/yt-dlp", .ffmpeg = "/tools/ffmpeg", .deno = "/tools/deno" };
    var env = std.process.EnvMap.init(arena.allocator());
    const argv = try commandArgs(arena.allocator(), programs, "/test dir/90%", &.{
        "-ABCDEFGHIJ", "hHAziowW_Vg", "https://youtu.be/dQw4w9WgXcQ", "--example-flag with a space", "ABCDEFGHIJ!",
    }, .{}, null, &env);
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |want, actual| try std.testing.expectEqualStrings(want, actual);
}

test "configured media and inspection modes generate the corresponding yt-dlp options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var env = std.process.EnvMap.init(allocator);
    const programs: Programs = .{ .yt_dlp = "/tools/yt-dlp", .ffmpeg = "/tools/ffmpeg", .deno = "/tools/deno" };
    const download = try commandArgs(allocator, programs, "/test", &.{"example.test"}, .{
        .playlist_items = "1:3",
        .audio_format = "opus",
        .subtitle_languages = "en,fr",
        .auto_subs = true,
        .thumbnail = true,
        .info_json = true,
        .section = "*10-20",
        .rate_limit = "2M",
        .archive = "/test/archive.txt",
    }, "/test/paths.jsonl", &env);
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "--playlist-items", "1:3" },
        .{ "--format", "bestaudio/best" },
        .{ "--audio-format", "opus" },
        .{ "--sub-langs", "en,fr" },
        .{ "--download-sections", "*10-20" },
        .{ "--limit-rate", "2M" },
        .{ "--download-archive", "/test/archive.txt" },
        .{ "--print-to-file", "after_move:%(filepath)j" },
    };
    for (expected) |pair| {
        const i = indexOfArg(download, pair[0]) orelse return error.ArgumentNotFound;
        try std.testing.expectEqualStrings(pair[1], download[i + 1]);
    }
    for ([_][]const u8{ "--yes-playlist", "--extract-audio", "--write-subs", "--write-auto-subs", "--write-thumbnail", "--write-info-json", "--no-simulate" }) |flag| {
        try std.testing.expect(indexOfArg(download, flag) != null);
    }
    try std.testing.expect(indexOfArg(download, "--remux-video") == null);

    const inspection = try commandArgs(allocator, programs, "/test", &.{"example.test"}, .{
        .inspection = .playlist,
        .archive = "/test/archive.txt",
    }, "/test/paths.jsonl", &env);
    for ([_][]const u8{ "--yes-playlist", "--flat-playlist", "--simulate", "--dump-json" }) |flag| {
        try std.testing.expect(indexOfArg(inspection, flag) != null);
    }
    for ([_][]const u8{ "--no-simulate", "--output", "--download-archive", "--print-to-file", "--playlist-items" }) |flag| {
        try std.testing.expect(indexOfArg(inspection, flag) == null);
    }
}

test "variable expansion retains literal dollar signs in paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var env = std.process.EnvMap.init(allocator);
    const programs: Programs = .{ .yt_dlp = "/tools/yt-dlp", .ffmpeg = "/$HOME/ffmpeg", .deno = "/tools/deno" };
    const argv = try commandArgs(allocator, programs, "/media/$HOME/90%", &.{"example.test"}, .{
        .archive = "/state/$PATH/downloads.txt",
    }, "/state/80%/$PATH/results.jsonl", &env);
    const output = indexOfArg(argv, "--output") orelse return error.ArgumentNotFound;
    const print_to_file = indexOfArg(argv, "--print-to-file") orelse return error.ArgumentNotFound;
    const archive = indexOfArg(argv, "--download-archive") orelse return error.ArgumentNotFound;
    const ffmpeg = indexOfArg(argv, "--ffmpeg-location") orelse return error.ArgumentNotFound;
    try std.testing.expectEqualStrings("${ALLONSY_YTDLP_OUTPUT_TEMPLATE}", argv[output + 1]);
    try std.testing.expectEqualStrings("${ALLONSY_YTDLP_RESULTS_TEMPLATE}", argv[print_to_file + 2]);
    try std.testing.expectEqualStrings("${ALLONSY_YTDLP_ARCHIVE_PATH}", argv[archive + 1]);
    try std.testing.expectEqualStrings("${ALLONSY_YTDLP_FFMPEG_PATH}", argv[ffmpeg + 1]);
    try std.testing.expectEqualStrings("/media/$HOME/90%%/%(title).150B [%(id).45B].%(ext)s", env.get("ALLONSY_YTDLP_OUTPUT_TEMPLATE").?);
    try std.testing.expectEqualStrings("/state/80%%/$PATH/results.jsonl", env.get("ALLONSY_YTDLP_RESULTS_TEMPLATE").?);
    try std.testing.expectEqualStrings("/state/$PATH/downloads.txt", env.get("ALLONSY_YTDLP_ARCHIVE_PATH").?);
    try std.testing.expectEqualStrings("/$HOME/ffmpeg", env.get("ALLONSY_YTDLP_FFMPEG_PATH").?);
}

fn indexOfArg(args: []const []const u8, expected: []const u8) ?usize {
    for (args, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, expected)) return index;
    }
    return null;
}

test "capture drains both child streams and retains its exit status" {
    const allocator = std.testing.allocator;
    var log = std.Io.Writer.Allocating.init(allocator);
    defer log.deinit();
    var stdout = std.Io.Writer.Allocating.init(allocator);
    defer stdout.deinit();
    var child = std.process.Child.init(&.{ "/bin/sh", "-c", "printf out; printf err >&2; exit 7" }, allocator);
    const status = try runCaptured(&child, &stdout.writer, .{ .log = &log.writer, .results_path = "unused" });
    try std.testing.expectEqual(@as(u8, 7), status.Exited);
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "out") != null);
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "err") != null);
    try std.testing.expectEqualStrings(log.written(), stdout.written());
}

test "child environment keeps proxy and locale settings and drops unrelated variables" {
    var env = std.process.EnvMap.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HTTPS_PROXY", "http://example.test:3128");
    try env.put("LC_ALL", "C");
    try env.put("PYTHONPATH", "/unrelated");
    try env.put("ALLONSY_YTDLP_OUTPUT_TEMPLATE", "/unrelated");

    var filtered = try childEnvironment(std.testing.allocator, &env, false);
    defer filtered.deinit();
    try std.testing.expectEqualStrings("http://example.test:3128", filtered.get("HTTPS_PROXY").?);
    try std.testing.expectEqualStrings("C", filtered.get("LC_ALL").?);
    try std.testing.expect(filtered.get("PYTHONPATH") == null);
    try std.testing.expect(filtered.get("ALLONSY_YTDLP_OUTPUT_TEMPLATE") == null);
    try std.testing.expect(filtered.get("HOME") == null);
}

test "browser session is passed only for an explicit browser cookie request on Linux" {
    var env = std.process.EnvMap.init(std.testing.allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", "/fixture/config");
    try env.put("DBUS_SESSION_BUS_ADDRESS", "unix:path=/fixture/bus");
    try env.put("SSH_AUTH_SOCK", "/fixture/ssh");

    var regular = try childEnvironment(std.testing.allocator, &env, false);
    defer regular.deinit();
    try std.testing.expect(regular.get("XDG_CONFIG_HOME") == null);
    try std.testing.expect(regular.get("DBUS_SESSION_BUS_ADDRESS") == null);

    var browser = try childEnvironment(std.testing.allocator, &env, true);
    defer browser.deinit();
    if (builtin.os.tag == .linux) {
        try std.testing.expectEqualStrings("/fixture/config", browser.get("XDG_CONFIG_HOME").?);
        try std.testing.expectEqualStrings("unix:path=/fixture/bus", browser.get("DBUS_SESSION_BUS_ADDRESS").?);
    }
    try std.testing.expect(browser.get("SSH_AUTH_SOCK") == null);
}
