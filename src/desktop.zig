const std = @import("std");
const builtin = @import("builtin");
const download = @import("download.zig");
const paths = @import("paths.zig");
const player = @import("player.zig");
const transfer = @import("transfer.zig");
const setup = @import("setup.zig");

test {
    _ = player;
    _ = setup;
    _ = transfer;
    if (builtin.os.tag == .macos) _ = @import("ytdlp_update.zig");
}
const state = @import("state.zig");
const App = @import("workflow.zig").App;

const Request = struct {
    op: enum {
        snapshot,
        setup_status,
        setup_install,
        setup_guide,
        ytdlp_update,
        ytdlp_reset,
        inspect,
        inspect_playlist,
        enqueue,
        enqueue_batch,
        run,
        retry,
        retry_failed,
        pause,
        resume_job,
        cancel,
        remove,
        log,
        player_open,
        transfer_interfaces,
        transfer_open,
        transfer_stop,
        open,
        reveal,
        profile_save,
        profile_remove,
        subscription_add,
        subscription_remove,
        subscription_run,
        subscription_reconcile,
        subscription_auto_check,
        subscription_active,
        convert,
        library_import,
        library_export,
        library_metrics,
        library_dates,
        library_metadata,
        library_search_subtitles,
        library_search_bookmarks,
        playback_details,
        playback_position,
        playback_bookmark,
        library_favorite,
        library_tags,
        backup_save,
        backup_restore,
    },
    id: ?u64 = null,
    attempt: ?u64 = null,
    position_ms: ?u64 = null,
    language: []const u8 = "",
    embedded: bool = false,
    include_playback: bool = false,
    old_root: ?[]const u8 = null,
    new_root: ?[]const u8 = null,
    media_ids: ?[]const u64 = null,
    source: ?[]const u8 = null,
    output: ?[]const u8 = null,
    tags: []const u8 = "",
    notes: ?[]const u8 = null,
    enabled: bool = false,
    sources: []const []const u8 = &.{},
    name: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    match_host: ?[]const u8 = null,
    match_url: ?[]const u8 = null,
    every_hours: u32 = 24,
    player_target: player.Target = .mp4,
    transcode: bool = false,
    address: ?[]const u8 = null,
    port: u16 = 0,
    owner_pid: u32 = 0,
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
    duration: ?f64 = null,
    formats: []Format = &.{},
    entries: []const ?MediaInfo = &.{},
};

pub fn main() void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var buffer: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writerStreaming(&buffer);
    defer stdout.interface.flush() catch {};
    var messages: std.Io.Writer.Allocating = .init(allocator);
    defer messages.deinit();
    const args = std.process.argsAlloc(allocator) catch return;
    const worker: Worker = if (args.len == 2 and std.mem.eql(u8, args[1], "--player-worker")) .player else if (args.len == 2 and std.mem.eql(u8, args[1], "--transfer-worker")) .transfer else .request;
    run(allocator, &stdout.interface, &messages.writer, worker) catch |err| {
        const details = std.mem.trim(u8, messages.written(), " \r\n\t");
        const message = if (details.len > 0 and std.unicode.utf8ValidateSlice(details)) details else switch (err) {
            error.MissingSource => "Enter a video URL or YouTube video ID.",
            error.InvalidBatch => "Paste or drop between 1 and 100 links.",
            error.InvalidFilenameTemplate => "Enter a filename template ending in .%(ext)s. Set the folder separately.",
            error.MissingClipInTemplate => "Include %(section_start)s or %(section_end)s in a filename template for multiple clips.",
            error.MultipleCookieSources => "Choose either a cookie file or a browser profile.",
            error.InvalidRequestHeader => "Enter one HTTP header per line in Name: Value format.",
            error.MissingName => "Enter a name.",
            error.MissingOutput => "Choose an output file.",
            error.MissingId => "Select an item first.",
            error.InvalidInterval => "Enter an interval of at least one hour.",
            error.NoFormats => "No downloadable formats were found for this source.",
            error.EmptyPlaylist => "No playlist entries were found for this source.",
            error.MediaProbeFailed => "Could not read metadata from this media file.",
            error.InvalidSubtitleQuery => "Enter a subtitle search term under 512 bytes.",
            error.InvalidSubtitleLanguage => "Choose a subtitle language code under 36 bytes.",
            error.UnknownLibraryItem => "This file is no longer in the library.",
            error.InvalidPlaybackPosition => "Choose a valid position in the file.",
            error.InvalidBookmarkLabel => "Use a bookmark label of 1 to 120 bytes.",
            error.TooManyBookmarks => "This file already has 100 bookmarks.",
            error.InvalidBackupPlayback => "The backup contains invalid playback positions or bookmarks.",
            error.InvalidBackupMediaPath => "The backup contains a media path outside the original folder.",
            error.JobFailed => "A job failed. Open its log for details.",
            error.PreviewMediaUnavailable => "The library file is empty or has moved.",
            error.PreviewUnsupported => "This file format cannot be played in Allonsy.",
            error.PlayerUnavailable => "The embedded player could not start.",
            error.TransferNetworkUnavailable => "Connect to the same Wi-Fi or private network as your phone.",
            error.TransferUnavailable => "The phone transfer could not be started or stopped.",
            error.TransferFileUnavailable => "This library file has moved or cannot be shared.",
            error.SetupInProgress => "Another Allonsy window is already installing download tools.",
            error.SetupManagerUnavailable => "Set up Homebrew or WinGet first, then check again.",
            error.BundledSetupUnavailable => "Reinstall Allonsy from the disk image to restore the bundled tools.",
            error.UpdateUnavailable => "Download engine updates are available in the packaged macOS app.",
            error.UpdateInProgress => "A download engine update is already running. Try again in a moment.",
            error.UpdateQueueActive => "Wait for the download queue to finish, then check for the update again.",
            error.UpdateDirectoryNotPrivate => "Allonsy could not safely use the download engine update folder.",
            error.UpdateDownloadFailed => "Could not download the yt-dlp update. Check your connection and try again.",
            error.UnverifiedUpdate => "Allonsy could not verify the yt-dlp update.",
            error.UpdateCannotLaunch => "The yt-dlp update could not run on this Mac.",
            error.OpenSetupGuideFailed => "The setup guide could not be opened.",
            error.OperationFailed => "The operation failed.",
            else => @errorName(err),
        };
        std.json.Stringify.value(.{ .ok = false, .message = message }, .{}, &stdout.interface) catch {};
        if (worker != .request) stdout.interface.writeByte('\n') catch {};
    };
}

const Worker = enum { request, player, transfer };

fn run(allocator: std.mem.Allocator, output: *std.Io.Writer, diagnostics: *std.Io.Writer, worker: Worker) !void {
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
    if (builtin.os.tag == .macos) app.bundled = try bundledTools(allocator);
    app.live_output = false;

    if (worker == .player) {
        if (request.op != .player_open) return error.PlayerUnavailable;
        return player.serve(app, request.id orelse return error.MissingId, request.player_target, request.transcode, output);
    }
    if (worker == .transfer) {
        if (request.op != .transfer_open) return error.TransferUnavailable;
        return transfer.serve(app, request.id orelse return error.MissingId, request.address orelse return error.TransferNetworkUnavailable, request.owner_pid, output);
    }

    switch (request.op) {
        .player_open => try player.open(app, request.id orelse return error.MissingId, request.player_target, request.transcode, output),
        .transfer_interfaces => try respond(output, try transfer.availableInterfaces(app.allocator)),
        .transfer_open => try transfer.open(app, request.id orelse return error.MissingId, request.address orelse return error.TransferNetworkUnavailable, output),
        .transfer_stop => {
            transfer.stop(request.port, request.source orelse return error.TransferUnavailable) catch return error.TransferUnavailable;
            try respond(output, null);
        },
        .snapshot => try snapshot(app, output),
        .setup_status => try respond(output, try setup.status(app)),
        .setup_install => try respond(output, try setup.install(app)),
        .setup_guide => {
            if (app.bundled != null) return error.BundledSetupUnavailable;
            try setup.openGuide(app);
            try respond(output, null);
        },
        .ytdlp_update, .ytdlp_reset => {
            if (builtin.os.tag != .macos) return error.UpdateUnavailable;
            const bundle = app.bundled orelse return error.UpdateUnavailable;
            const version = bundle.yt_dlp_version orelse return error.UpdateUnavailable;
            const updater = @import("ytdlp_update.zig");
            if (request.op == .ytdlp_update) {
                try respond(output, try updater.update(allocator, &env, app.store, version));
            } else {
                try updater.reset(app.store);
                try respond(output, .{ .version = version });
            }
        },
        .library_metrics => try respond(output, try app.libraryMetrics()),
        .library_dates => try respond(output, try app.libraryDates()),
        .library_metadata => try respond(output, try app.libraryMetadata(request.id orelse return error.MissingId)),
        .library_search_subtitles => {
            const query = request.source orelse "";
            if (request.embedded) {
                try respond(output, try app.searchEmbeddedSubtitles(query, request.language, "", request.media_ids));
            } else try respond(output, try app.searchSubtitles(query, request.language));
        },
        .library_search_bookmarks => try respond(output, try app.searchBookmarks(request.source orelse "")),
        .playback_details => try respond(output, try app.playbackDetails(request.id orelse return error.MissingId)),
        .playback_position => try respond(output, try app.changePlayback(request.id orelse return error.MissingId, .{
            .position = request.position_ms orelse return error.InvalidPlaybackPosition,
        })),
        .playback_bookmark => try respond(output, try app.changePlayback(request.id orelse return error.MissingId, .{
            .bookmark = .{ .position_ms = request.position_ms orelse return error.InvalidPlaybackPosition, .label = request.name },
        })),
        .inspect, .inspect_playlist => {
            const source = try required(request.source, error.MissingSource);
            var options = try app.inspectionOptions(source, request.profile, request.options);
            options.inspection = if (request.op == .inspect_playlist) .playlist else .details;
            const programs = try app.findPrograms();
            const result = try download.inspect(app.allocator, app.env, programs, source, options);
            try checkInspection(app, result);
            if (request.op == .inspect_playlist) {
                try writePlaylist(app.allocator, result.stdout, output);
            } else {
                try writeFormats(app.allocator, result.stdout, output);
            }
        },
        .enqueue => {
            const id = try app.enqueue(.{
                .sources = &.{try required(request.source, error.MissingSource)},
                .options = request.options,
                .profile = request.profile,
                .disable_audio_extraction = request.disable_audio_extraction,
            });
            try respond(output, .{ .id = id });
        },
        .enqueue_batch => {
            if (request.sources.len == 0 or request.sources.len > 100) return error.InvalidBatch;
            const sources = try allocator.alloc([]const u8, request.sources.len);
            for (request.sources, sources) |source, *selected| {
                selected.* = try required(source, error.MissingSource);
            }
            const ids = try app.enqueueSeparately(.{
                .sources = sources,
                .options = request.options,
                .profile = request.profile,
                .disable_audio_extraction = request.disable_audio_extraction,
            });
            try respond(output, .{ .ids = ids });
        },
        .log => try respond(output, try readLog(app, request.id orelse return error.MissingId, 24 * 1024)),
        else => {
            try act(app, request);
            try respond(output, .{});
        },
    }
}

fn bundledTools(allocator: std.mem.Allocator) !?download.BundledTools {
    const executable = try std.fs.selfExePathAlloc(allocator);
    defer allocator.free(executable);
    const macos = std.fs.path.dirname(executable) orelse return null;
    const contents = std.fs.path.dirname(macos) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(macos), "MacOS") or
        !std.mem.eql(u8, std.fs.path.basename(contents), "Contents")) return null;
    var directory = try std.fs.openDirAbsolute(contents, .{});
    defer directory.close();
    const version_file = "Resources/yt-dlp-version";
    const raw = directory.readFileAlloc(allocator, version_file, 64) catch |err| switch (err) {
        error.FileNotFound => blk: {
            directory.access("Helpers", .{}) catch |missing| if (missing == error.FileNotFound) return null;
            break :blk "";
        },
        else => "",
    };
    const version = std.mem.trim(u8, raw, "\r\n");
    return .{
        .directory = try std.fs.path.join(allocator, &.{ contents, "Helpers" }),
        .yt_dlp_version = if (@import("ytdlp_update.zig").versionOrder(version) != null) version else null,
    };
}

fn act(app: App, request: Request) !void {
    switch (request.op) {
        .run => if (try app.runQueue(request.id) != 0) return error.JobFailed,
        .retry => {
            const id = request.id orelse return error.MissingId;
            try checkStatus(try app.queue(.{ .retry = id }));
            if (try app.runQueue(id) != 0) return error.JobFailed;
        },
        .retry_failed => try checkStatus(try app.queue(.retry_failed)),
        .pause, .cancel => try app.interruptJob(request.id orelse return error.MissingId, request.attempt, if (request.op == .pause) .pause else .cancel),
        .resume_job => {
            const id = request.id orelse return error.MissingId;
            try checkStatus(try app.queue(.{ .resume_job = id }));
            if (try app.runQueue(id) != 0) return error.JobFailed;
        },
        .remove => try checkStatus(try app.queue(.{ .remove = request.id orelse return error.MissingId })),
        .open => try checkStatus(try app.library(.{ .open = request.id orelse return error.MissingId })),
        .reveal => try checkStatus(try app.library(.{ .reveal = request.id orelse return error.MissingId })),
        .convert => try checkStatus(try app.library(.{ .convert = .{
            .id = request.id orelse return error.MissingId,
            .output = try required(request.output, error.MissingOutput),
        } })),
        .library_import => try checkStatus(try app.library(.{ .import_file = try required(request.source, error.MissingSource) })),
        .library_export => try app.exportLibrary(try required(request.output, error.MissingOutput)),
        .backup_save => {
            const destination = try required(request.output, error.MissingOutput);
            try checkStatus(try app.backup(if (request.include_playback) .{ .save_portable = destination } else .{ .save = destination }));
        },
        .backup_restore => {
            const source = try required(request.source, error.MissingSource);
            if (request.old_root == null and request.new_root == null) {
                try checkStatus(try app.backup(.{ .restore = source }));
            } else {
                try app.restoreMovedBackup(source, try required(request.old_root, error.MissingSource), try required(request.new_root, error.MissingOutput));
            }
        },
        .library_favorite => try checkStatus(try app.library(.{ .favorite = .{
            .id = request.id orelse return error.MissingId,
            .enabled = request.enabled,
        } })),
        .library_tags => try checkStatus(try app.library(.{ .details = .{
            .id = request.id orelse return error.MissingId,
            .tags = request.tags,
            .notes = request.notes,
        } })),
        .profile_save => try checkStatus(try app.profile(.{ .set = .{
            .name = request.name orelse return error.MissingName,
            .options = request.options,
            .match_host = request.match_host,
            .match_url = request.match_url,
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
        .subscription_reconcile => if (try app.subscription(.{ .reconcile = request.name orelse return error.MissingName }) != 0) return error.JobFailed,
        .subscription_auto_check => try app.setAutomaticChecks(request.enabled),
        .subscription_active => try checkStatus(try app.subscription(.{ .active = .{
            .name = request.name orelse return error.MissingName,
            .enabled = request.enabled,
        } })),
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
    const JobView = struct { job: state.Job, progress: ?f64, playlist_position: ?PlaylistPosition };
    const jobs = try app.allocator.alloc(JobView, data.jobs.items.len);
    for (jobs, data.jobs.items) |*view, job| {
        const log = if (job.status == .running) try readLog(app, job.id, 16 * 1024) else "";
        view.* = .{
            .job = job,
            .progress = findProgress(log),
            .playlist_position = findPlaylistPosition(log),
        };
    }
    try respond(output, .{
        .jobs = jobs,
        .profiles = data.profiles.items,
        .subscriptions = data.subscriptions.items,
        .auto_check_subscriptions = data.auto_check_subscriptions,
        .media = data.media.items,
        .worker_active = worker_active,
        .platform = @tagName(builtin.os.tag),
        .home = try paths.absolute(app.allocator, app.home, app.home),
        .destination = try paths.destination(app.allocator, app.home, null),
    });
}

fn writeFormats(allocator: std.mem.Allocator, json: []const u8, output: *std.Io.Writer) !void {
    const media = try std.json.parseFromSliceLeaky(MediaInfo, allocator, json, .{ .ignore_unknown_fields = true });
    const playable = playableMedia(media) orelse return error.NoFormats;
    try respond(output, .{ .title = playable.title, .duration = playable.duration, .formats = playable.formats });
}

fn writePlaylist(allocator: std.mem.Allocator, json_lines: []const u8, output: *std.Io.Writer) !void {
    const Entry = struct { playlist_index: ?u32 = null, title: ?[]const u8 = null };
    const View = struct { index: u32, title: ?[]const u8 };
    var entries: std.ArrayList(View) = .empty;
    var lines = std.mem.tokenizeAny(u8, json_lines, "\r\n");
    while (lines.next()) |line| {
        const entry = std.json.parseFromSliceLeaky(Entry, allocator, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        const index = entry.playlist_index orelse continue;
        if (index == 0) continue;
        try entries.append(allocator, .{ .index = index, .title = entry.title });
    }
    if (entries.items.len == 0) return error.EmptyPlaylist;
    try respond(output, entries.items);
}

fn checkInspection(app: App, result: std.process.Child.RunResult) !void {
    switch (result.term) {
        .Exited => |code| if (code != 0) {
            try app.stderr.writeAll(result.stderr);
            return error.OperationFailed;
        },
        else => return error.OperationFailed,
    }
}

fn playableMedia(media: MediaInfo) ?MediaInfo {
    var count: usize = 0;
    for (media.formats) |format| {
        if (std.mem.eql(u8, format.vcodec orelse "", "none") and std.mem.eql(u8, format.acodec orelse "", "none")) continue;
        media.formats[count] = format;
        count += 1;
    }
    if (count > 0) return .{ .title = media.title, .duration = media.duration, .formats = media.formats[0..count] };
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

const PlaylistPosition = struct { item: u32, total: u32 };

fn findPlaylistPosition(log: []const u8) ?PlaylistPosition {
    var lines = std.mem.splitBackwardsScalar(u8, log, '\n');
    const prefix = "[download] Downloading item ";
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Job #")) return null;
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const payload = std.mem.trimEnd(u8, line[prefix.len..], " \r");
        const separator = std.mem.indexOf(u8, payload, " of ") orelse continue;
        const item = std.fmt.parseInt(u32, payload[0..separator], 10) catch continue;
        const total = std.fmt.parseInt(u32, payload[separator + 4 ..], 10) catch continue;
        if (item != 0 and item <= total) return .{ .item = item, .total = total };
    }
    return null;
}

test "progress uses the current attempt and ignores unrelated lines" {
    try std.testing.expectEqual(@as(?f64, 42.5), findProgress("Job #3\n[download]  42.5% of 10 MiB\n[download] Destination: test%file.mkv\n"));
    try std.testing.expectEqual(@as(?f64, null), findProgress("[download] 100% of 10 MiB\n\nJob #3\n"));
    const playlist = "Job #3\n[download] Downloading item 1 of 3\n[download] Downloading item 2 of 3\n[download] 42.5% of 1MiB\n";
    try std.testing.expectEqual(@as(?PlaylistPosition, .{ .item = 2, .total = 3 }), findPlaylistPosition(playlist));
    try std.testing.expectEqual(@as(?PlaylistPosition, null), findPlaylistPosition("[download] Downloading item 2 of 3\n\nJob #3\n"));
}

test "format inspection skips storyboards and retains media with unknown codecs" {
    const parsed = try std.json.parseFromSlice(MediaInfo, std.testing.allocator,
        \\{"entries":[null,
        \\  {"formats":[{"format_id":"sb1","vcodec":"none","acodec":"none"}]},
        \\  {"title":"Clip","duration":42.5,"formats":[{"format_id":"sb0","vcodec":"none","acodec":"none"},
        \\  {"format_id":"137","vcodec":"avc1","acodec":"none"},{"format_id":"source"}]}]}
    , .{});
    defer parsed.deinit();
    const media = playableMedia(parsed.value).?;
    try std.testing.expectEqualStrings("Clip", media.title.?);
    try std.testing.expectEqual(@as(?f64, 42.5), media.duration);
    try std.testing.expectEqual(@as(usize, 2), media.formats.len);
    try std.testing.expectEqualStrings("137", media.formats[0].format_id);
    try std.testing.expectEqualStrings("source", media.formats[1].format_id);
}
