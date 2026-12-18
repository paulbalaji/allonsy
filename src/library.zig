const std = @import("std");
const caption_cache = @import("caption_cache.zig");
const download = @import("download.zig");
const paths = @import("paths.zig");
const state = @import("state.zig");

const Allocator = std.mem.Allocator;
const Stat = std.fs.File.Stat;

pub const DuplicateGroup = struct {
    bytes: u64,
    ids: []const u64,
};

pub const Metrics = struct {
    available: usize = 0,
    missing: usize = 0,
    unreadable: usize = 0,
    bytes: u64 = 0,
    duplicates: []const DuplicateGroup = &.{},
};

pub const SubtitleHit = struct {
    id: u64,
    track: []const u8,
    seconds: f64,

    fn newestFirst(_: void, first: SubtitleHit, second: SubtitleHit) bool {
        return first.id > second.id;
    }
};

pub const SubtitleSearch = struct {
    hits: []SubtitleHit,
    complete: bool,
};

pub fn searchSubtitles(allocator: Allocator, items: []const state.Media, query: []const u8, language: []const u8) ![]SubtitleHit {
    const phrase = std.mem.trim(u8, query, " \t\r\n");
    if (phrase.len == 0 or phrase.len > 512) return error.InvalidSubtitleQuery;

    const Tracks = std.StringHashMapUnmanaged(std.ArrayList(u64));
    var folders: std.StringHashMapUnmanaged(Tracks) = .empty;
    for (items) |item| {
        if (!std.fs.path.isAbsolute(item.path)) continue;
        const directory = std.fs.path.dirname(item.path) orelse continue;
        const folder = try folders.getOrPutValue(allocator, directory, .empty);
        const file = try folder.value_ptr.getOrPutValue(allocator, std.fs.path.stem(item.path), .empty);
        try file.value_ptr.append(allocator, item.id);
    }

    var results: std.ArrayList(SubtitleHit) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var iterator = folders.iterator();
    const buffer = try allocator.alloc(u8, 4 * 1024 * 1024);
    defer allocator.free(buffer);
    while (iterator.next()) |folder| {
        var dir = std.fs.openDirAbsolute(folder.key_ptr.*, .{ .iterate = true }) catch continue;
        defer dir.close();
        var entries = dir.iterate();
        while (entries.next() catch null) |entry| {
            const extension = std.fs.path.extension(entry.name);
            if (!std.ascii.eqlIgnoreCase(extension, ".vtt") and !std.ascii.eqlIgnoreCase(extension, ".srt")) continue;
            if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
            const stem = std.fs.path.stem(entry.name);
            const base = subtitleLanguageStem(stem);
            const exact = folder.value_ptr.get(stem);
            const tag = if (exact == null and base != null) stem[base.?.len + 1 ..] else "und";
            if (!languageMatches(tag, language)) continue;
            const ids = exact orelse folder.value_ptr.get(base orelse continue) orelse continue;
            for (ids.items) |id| {
                if (!seen.contains(id)) break;
            } else continue;
            const path = try std.fs.path.join(allocator, &.{ folder.key_ptr.*, entry.name });
            defer allocator.free(path);
            const seconds = matchingCaption(path, phrase, buffer) orelse continue;
            for (ids.items) |id| {
                const existing = try seen.getOrPut(allocator, id);
                if (existing.found_existing) continue;
                try results.append(allocator, .{ .id = id, .track = try allocator.dupe(u8, entry.name), .seconds = seconds });
            }
        }
    }
    std.mem.sort(SubtitleHit, results.items, {}, SubtitleHit.newestFirst);
    return results.toOwnedSlice(allocator);
}

test "multiple matching tracks report each exact-stem item once, newest first" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    for ([_][]const u8{ "talk.en.srt", "talk.en.vtt" }) |name| {
        try temp.dir.writeFile(.{ .sub_path = name, .data = "00:02.500 --> 00:04.000\nneedle" });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try temp.dir.realpathAlloc(allocator, ".");
    const items = [_]state.Media{
        .{ .id = 1, .path = try std.fs.path.join(allocator, &.{ root, "talk.mkv" }) },
        .{ .id = 2, .path = try std.fs.path.join(allocator, &.{ root, "talk.en.mkv" }) },
        .{ .id = 3, .path = try std.fs.path.join(allocator, &.{ root, "talk.en.mp4" }) },
    };
    const hits = try searchSubtitles(allocator, &items, "needle", "");
    try std.testing.expectEqual(2, hits.len);
    try std.testing.expectEqual(3, hits[0].id);
    try std.testing.expectEqual(2, hits[1].id);
    try std.testing.expectEqualStrings(hits[0].track, hits[1].track);
}

fn languageMatches(tag: []const u8, requested: []const u8) bool {
    if (requested.len == 0 or std.ascii.eqlIgnoreCase(tag, requested)) return true;
    if (tag.len <= requested.len or tag[requested.len] != '-') return false;
    return std.ascii.eqlIgnoreCase(tag[0..requested.len], requested);
}

pub fn searchEmbedded(
    allocator: Allocator,
    env: *const std.process.EnvMap,
    bundled: ?download.BundledTools,
    diagnostics: *std.Io.Writer,
    store: state.Store,
    items: []const state.Media,
    sidecars: []SubtitleHit,
    query: []const u8,
    language: []const u8,
) !SubtitleSearch {
    if (sidecars.len == items.len) return .{ .hits = sidecars, .complete = true };
    const cache = caption_cache.Cache.open(store) catch null;
    defer if (cache) |value| value.close();
    var ffmpeg: ?[]const u8 = null;
    const phrase = std.mem.trim(u8, query, " \t\r\n");
    var hits: std.ArrayList(SubtitleHit) = .empty;
    try hits.appendSlice(allocator, sidecars);
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(allocator);
    for (sidecars) |item| try seen.put(allocator, item.id, {});
    const time_limit = 30 * std.time.ns_per_s;
    var scan = try std.time.Timer.start();
    var index_in_library = items.len;
    scan_files: while (index_in_library > 0) {
        index_in_library -= 1;
        const item = items[index_in_library];
        if (seen.contains(item.id) or !std.fs.path.isAbsolute(item.path)) continue;
        if (scan.read() >= time_limit) break;
        const observed = ObservedFile{ .item = item, .stat = mediaStat(item.path) catch continue };
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const probe_time = @min(time_limit -| scan.read(), download.media_probe_timeout);
        if (probe_time == 0) break;
        const parsed = probeSubtitleTracks(scratch, env, bundled, diagnostics, cache, observed, probe_time) catch |err| switch (err) {
            error.MissingProgram, error.MissingBundledProgram => return err,
            else => continue,
        };
        for (parsed.streams) |track| {
            const index = track.index orelse continue;
            const tag = track.tags.language orelse track.tags.LANGUAGE orelse "und";
            if (!std.mem.eql(u8, track.codec_type, "subtitle") or !languageMatches(tag, language)) continue;
            for (text_codecs) |codec| {
                if (std.mem.eql(u8, codec, track.codec_name)) break;
            } else continue;
            var track_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer track_arena.deinit();
            const extract_time = @min(time_limit -| scan.read(), download.media_probe_timeout);
            if (extract_time == 0) break :scan_files;
            const caption = embeddedCaption(track_arena.allocator(), allocator, env, bundled, diagnostics, &ffmpeg, cache, observed, index, extract_time) catch |err| switch (err) {
                error.MissingProgram, error.MissingBundledProgram => return err,
                else => continue,
            };
            const seconds = findCaption(caption, phrase) orelse continue;
            if (!observed.isCurrent()) continue :scan_files;
            try hits.append(allocator, .{
                .id = item.id,
                .track = try std.fmt.allocPrint(allocator, "Embedded · {s}", .{tag}),
                .seconds = seconds,
            });
            break;
        }
    }
    std.mem.sort(SubtitleHit, hits.items, {}, SubtitleHit.newestFirst);
    return .{ .hits = try hits.toOwnedSlice(allocator), .complete = scan.read() < time_limit };
}

const Track = struct {
    index: ?u32 = null,
    codec_type: []const u8 = "",
    codec_name: []const u8 = "",
    tags: struct { language: ?[]const u8 = null, LANGUAGE: ?[]const u8 = null } = .{},
};
const Probe = struct { streams: []const Track = &.{} };
const text_codecs = [_][]const u8{ "subrip", "ass", "ssa", "webvtt", "text", "mov_text", "ttml", "microdvd", "subviewer", "eia_608" };

fn probeSubtitleTracks(
    allocator: Allocator,
    env: *const std.process.EnvMap,
    bundled: ?download.BundledTools,
    diagnostics: *std.Io.Writer,
    cache: ?caption_cache.Cache,
    observed: ObservedFile,
    timeout: u64,
) !Probe {
    const cache_key = try caption_cache.key(observed.item.path, observed.stat, null);
    if (cache) |value| {
        if (value.get(allocator, cache_key, 2 * 1024 * 1024)) |metadata| {
            if (std.json.parseFromSliceLeaky(Probe, allocator, metadata, .{ .ignore_unknown_fields = true })) |parsed| {
                return parsed;
            } else |_| {}
        }
    }
    const metadata = try download.probeMedia(allocator, env, bundled, diagnostics, observed.item.path, timeout);
    const parsed = try std.json.parseFromSliceLeaky(Probe, allocator, metadata, .{ .ignore_unknown_fields = true });
    if (!observed.isCurrent()) return error.FileChanged;
    if (cache) |value| value.put(allocator, cache_key, metadata) catch {};
    return parsed;
}

fn embeddedCaption(
    scratch: Allocator,
    allocator: Allocator,
    env: *const std.process.EnvMap,
    bundled: ?download.BundledTools,
    diagnostics: *std.Io.Writer,
    ffmpeg: *?[]const u8,
    cache: ?caption_cache.Cache,
    observed: ObservedFile,
    stream: u32,
    timeout: u64,
) ![]const u8 {
    const cache_key = try caption_cache.key(observed.item.path, observed.stat, stream);
    if (cache) |value| {
        if (value.get(scratch, cache_key, 4 * 1024 * 1024)) |captions| return captions;
    }
    const executable = ffmpeg.* orelse if (bundled) |tools| try tools.find(allocator, "ffmpeg", diagnostics) else try download.findFfmpeg(allocator, env, diagnostics);
    ffmpeg.* = executable;
    const captions = try download.extractSubtitle(scratch, env, executable, observed.item.path, stream, timeout);
    if (!observed.isCurrent()) return error.FileChanged;
    if (cache) |value| value.put(scratch, cache_key, captions) catch {};
    return captions;
}

pub fn subtitleLanguageStem(stem: []const u8) ?[]const u8 {
    const language = std.fs.path.extension(stem);
    if (language.len < 3 or language.len > 36) return null;
    const primary = language[1 .. std.mem.indexOfScalar(u8, language, '-') orelse language.len];
    if (primary.len < 2 or primary.len > 3) return null;
    for (primary) |letter| if (!std.ascii.isAlphabetic(letter)) return null;
    for (language[1..]) |character| {
        if (!std.ascii.isAlphanumeric(character) and character != '-') return null;
    }
    return std.fs.path.stem(stem);
}

fn matchingCaption(path: []const u8, phrase: []const u8, buffer: []u8) ?f64 {
    const file = paths.openRegularFile(path) catch return null;
    defer file.close();
    const size = file.getEndPos() catch return null;
    if (size >= buffer.len) return null;
    const count = file.readAll(buffer[0..@intCast(size)]) catch return null;
    return findCaption(buffer[0..count], phrase);
}

fn findCaption(text: []const u8, phrase: []const u8) ?f64 {
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var timestamp: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) {
            timestamp = null;
        } else if (std.mem.indexOf(u8, line, " --> ")) |arrow| {
            timestamp = line[0..arrow];
        } else if (timestamp) |start| {
            if (std.ascii.indexOfIgnoreCase(line, phrase) == null) continue;
            if (captionSeconds(start)) |seconds| return seconds;
            timestamp = null;
        }
    }
    return null;
}

test "subtitle search skips malformed and expired cues before the first valid match" {
    const text =
        \\00:00:01.000 --> 00:00:02.000
        \\other words
        \\
        \\needle
        \\00:00:60,000 --> 00:01:01,000
        \\needle
        \\00:01:02,500 --> 00:01:04,000
        \\second line
        \\NEEDLE
        \\00:01:05,000 --> 00:01:06,000
        \\needle
    ;
    try std.testing.expectEqual(@as(?f64, 62.5), findCaption(text, "needle"));
    try std.testing.expectEqual(null, findCaption(text ++ "\xff", "needle"));
}

fn captionSeconds(timestamp: []const u8) ?f64 {
    const decimal = std.mem.indexOfAny(u8, timestamp, ".,") orelse return null;
    const fraction = timestamp[decimal + 1 ..];
    if (fraction.len != 3) return null;
    const millis = std.fmt.parseInt(u32, fraction, 10) catch return null;
    if (millis > 999) return null;
    var components = std.mem.splitBackwardsScalar(u8, timestamp[0..decimal], ':');
    const seconds = std.fmt.parseInt(u32, components.next() orelse return null, 10) catch return null;
    const minutes = std.fmt.parseInt(u32, components.next() orelse return null, 10) catch return null;
    const hours = std.fmt.parseInt(u32, components.next() orelse "0", 10) catch return null;
    if (seconds >= 60 or minutes >= 60 or components.next() != null) return null;
    const total = @as(u64, hours) * 3600 + minutes * 60 + seconds;
    return @as(f64, @floatFromInt(total)) + @as(f64, @floatFromInt(millis)) / 1000;
}

const ObservedFile = struct {
    item: state.Media,
    stat: Stat,

    fn stable(self: ObservedFile, stat: Stat) bool {
        return stat.kind == .file and stat.inode == self.stat.inode and
            stat.size == self.stat.size and stat.mtime == self.stat.mtime and stat.ctime == self.stat.ctime;
    }

    fn isCurrent(self: ObservedFile) bool {
        return self.stable(mediaStat(self.item.path) catch return false);
    }

    fn digest(self: ObservedFile) ![32]u8 {
        const file = try paths.openRegularFile(self.item.path);
        defer file.close();
        if (!self.stable(try file.stat())) return error.FileChanged;
        var hasher = std.crypto.hash.Blake3.init(.{});
        var buffer: [64 * 1024]u8 = undefined;
        var remaining = self.stat.size;
        while (remaining > 0) {
            const count = try file.read(buffer[0..@min(buffer.len, remaining)]);
            if (count == 0) return error.FileChanged;
            hasher.update(buffer[0..count]);
            remaining -= count;
        }
        if (!self.stable(try file.stat())) return error.FileChanged;
        var result: [32]u8 = undefined;
        hasher.final(&result);
        return result;
    }
};

fn mediaStat(path: []const u8) !Stat {
    const file = try paths.openRegularFile(path);
    defer file.close();
    return file.stat();
}

/// The caller owns the allocation arena. Scan the catalog as it existed when
/// the request started without holding the shared state lock during file I/O.
pub fn measure(allocator: Allocator, items: []const state.Media) !Metrics {
    var result: Metrics = .{};
    var observed: std.ArrayList(ObservedFile) = .empty;
    var size_counts: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer observed.deinit(allocator);
    defer size_counts.deinit(allocator);
    for (items) |item| {
        if (!std.fs.path.isAbsolute(item.path)) {
            result.unreadable += 1;
            continue;
        }
        const stat = std.fs.cwd().statFile(item.path) catch |err| {
            switch (err) {
                error.FileNotFound, error.NotDir => result.missing += 1,
                else => result.unreadable += 1,
            }
            continue;
        };
        if (stat.kind != .file) {
            result.unreadable += 1;
            continue;
        }
        try observed.append(allocator, .{ .item = item, .stat = stat });
        const count = try size_counts.getOrPutValue(allocator, stat.size, 0);
        count.value_ptr.* += 1;
        result.available += 1;
        result.bytes += stat.size;
    }

    const HashKey = struct { bytes: u64, digest: [32]u8 };
    const Group = struct { bytes: u64, ids: std.ArrayList(u64) = .empty };
    var by_hash: std.AutoHashMapUnmanaged(HashKey, usize) = .empty;
    var groups: std.ArrayList(Group) = .empty;
    defer by_hash.deinit(allocator);
    defer {
        for (groups.items) |*group| group.ids.deinit(allocator);
        groups.deinit(allocator);
    }
    for (observed.items) |file| {
        if (size_counts.get(file.stat.size).? < 2) continue;
        const digest = file.digest() catch {
            result.available -= 1;
            result.bytes -= file.stat.size;
            result.unreadable += 1;
            continue;
        };
        const match = try by_hash.getOrPut(allocator, .{ .bytes = file.stat.size, .digest = digest });
        if (!match.found_existing) {
            match.value_ptr.* = groups.items.len;
            try groups.append(allocator, .{ .bytes = file.stat.size });
        }
        try groups.items[match.value_ptr.*].ids.append(allocator, file.item.id);
    }

    var duplicates: std.ArrayList(DuplicateGroup) = .empty;
    for (groups.items) |*group| {
        if (group.ids.items.len < 2) continue;
        try duplicates.append(allocator, .{ .bytes = group.bytes, .ids = try group.ids.toOwnedSlice(allocator) });
    }
    result.duplicates = try duplicates.toOwnedSlice(allocator);
    return result;
}

test "measure uses live sizes and reports only byte-for-byte duplicates" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(.{ .sub_path = "a.mkv", .data = "same" });
    try temp.dir.writeFile(.{ .sub_path = "b.mkv", .data = "same" });
    try temp.dir.writeFile(.{ .sub_path = "c.mkv", .data = "diff" });
    try temp.dir.writeFile(.{ .sub_path = "d.mkv", .data = "different length" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try temp.dir.realpathAlloc(allocator, ".");
    const files = [_][]const u8{ "a.mkv", "b.mkv", "c.mkv", "d.mkv", "missing.mkv" };
    var items: [files.len]state.Media = undefined;
    for (&items, files, 1..) |*item, file, id| {
        item.* = .{ .id = id, .path = try std.fs.path.join(allocator, &.{ root, file }), .bytes = 1 };
    }
    const metrics = try measure(allocator, &items);
    try std.testing.expectEqual(@as(usize, 4), metrics.available);
    try std.testing.expectEqual(@as(usize, 1), metrics.missing);
    try std.testing.expectEqual(@as(u64, 28), metrics.bytes);
    try std.testing.expectEqual(@as(usize, 1), metrics.duplicates.len);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2 }, metrics.duplicates[0].ids);
}
