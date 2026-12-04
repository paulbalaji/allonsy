const std = @import("std");
const state = @import("state.zig");

const file_name = "playback.json";
pub const max_position_ms = 365 * 24 * 60 * 60 * 1000;

pub const Bookmark = struct {
    position_ms: u64,
    label: []const u8,
};

pub const Entry = struct {
    id: u64,
    path: []const u8,
    position_ms: u64 = 0,
    bookmarks: []const Bookmark = &.{},
};

pub const Hit = struct {
    id: u64,
    position_ms: u64,
    label: []const u8,
};

const Document = struct {
    version: u32 = 1,
    entries: []Entry = &.{},
};

/// Playback data is local to this state directory. Older releases can still read
/// and write the original state and backup documents.
pub fn load(store: state.Store, allocator: std.mem.Allocator) !std.ArrayList(Entry) {
    const file = store.directory.openFile(file_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return .empty,
        else => return err,
    };
    defer file.close();
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(&buffer);
    var json = std.json.Reader.init(allocator, &reader.interface);
    defer json.deinit();
    const document = try std.json.parseFromTokenSourceLeaky(Document, allocator, &json, .{});
    if (document.version != 1) return error.UnsupportedPlaybackVersion;
    return .fromOwnedSlice(document.entries);
}

pub fn save(store: state.Store, items: []Entry) !void {
    try store.saveDocument(file_name, Document{ .entries = items });
}

pub fn find(items: []Entry, media: state.Media) ?*Entry {
    for (items) |*item| {
        if (item.id == media.id and std.mem.eql(u8, item.path, media.path)) return item;
    }
    return null;
}

pub fn changeBookmark(allocator: std.mem.Allocator, entry: *Entry, position: u64, text: ?[]const u8) !void {
    const label = if (text) |value| std.mem.trim(u8, value, " \t\r\n") else null;
    if (label) |value| {
        if (value.len == 0 or value.len > 120 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidBookmarkLabel;
    }
    var bookmarks: std.ArrayList(Bookmark) = .empty;
    var updated = false;
    for (entry.bookmarks) |bookmark| {
        if (bookmark.position_ms != position) {
            try bookmarks.append(allocator, bookmark);
            continue;
        }
        if (label) |value| try bookmarks.append(allocator, .{ .position_ms = position, .label = value });
        updated = true;
    }
    if (!updated) {
        if (label) |value| {
            if (bookmarks.items.len >= 100) return error.TooManyBookmarks;
            try bookmarks.append(allocator, .{ .position_ms = position, .label = value });
        }
    }
    std.mem.sort(Bookmark, bookmarks.items, {}, struct {
        fn lessThan(_: void, a: Bookmark, b: Bookmark) bool {
            return a.position_ms < b.position_ms;
        }
    }.lessThan);
    entry.bookmarks = bookmarks.items;
}
