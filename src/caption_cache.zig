const std = @import("std");
const state = @import("state.zig");

const max_bytes = 64 * 1024 * 1024;
const max_entries = 512;
const Key = [64]u8;

pub const Cache = struct {
    directory: std.fs.Dir,

    pub fn open(store: state.Store) !Cache {
        const directory = "caption-cache-v1";
        store.directory.makeDir(directory) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        return .{ .directory = try store.directory.openDir(directory, .{ .iterate = true, .no_follow = true }) };
    }

    pub fn close(cache: Cache) void {
        var directory = cache.directory;
        directory.close();
    }

    pub fn get(cache: Cache, allocator: std.mem.Allocator, name: Key, limit: usize) ?[]u8 {
        const stat = cache.directory.statFile(&name) catch return null;
        if (stat.kind != .file or stat.size > limit) return null;
        return cache.directory.readFileAlloc(allocator, &name, limit) catch null;
    }

    pub fn put(cache: Cache, allocator: std.mem.Allocator, name: Key, bytes: []const u8) !void {
        // Cache contention can waste an extraction, but cannot delay a search.
        const lock = try cache.directory.createFile("cache.lock", .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .mode = 0o600,
        });
        defer lock.close();
        if (bytes.len > max_bytes) return;
        try cache.makeRoom(allocator, name, bytes.len);

        var buffer: [4096]u8 = undefined;
        var output = try cache.directory.atomicFile(&name, .{ .mode = 0o600, .write_buffer = &buffer });
        defer output.deinit();
        try output.file_writer.interface.writeAll(bytes);
        // Durability is unnecessary for a cache. Publish only complete files.
        try output.finish();
    }

    const Existing = struct {
        name: Key,
        size: u64,
        modified: i128,

        fn older(_: void, left: Existing, right: Existing) bool {
            return left.modified < right.modified;
        }
    };

    fn makeRoom(cache: Cache, allocator: std.mem.Allocator, name: Key, size: usize) !void {
        var files: std.ArrayList(Existing) = .empty;
        defer files.deinit(allocator);
        var total: u64 = size;
        var entries = cache.directory.iterate();
        while (try entries.next()) |entry| {
            if (entry.kind != .file or (entry.name.len != @sizeOf(Key) and entry.name.len != 16)) continue;
            for (entry.name) |char| {
                if (!std.ascii.isHex(char)) break;
            } else {
                if (entry.name.len == 16) {
                    // Any unfinished atomic write predates our exclusive lock.
                    try cache.directory.deleteFile(entry.name);
                    continue;
                }
                if (std.mem.eql(u8, entry.name, &name)) continue;
                const stat = cache.directory.statFile(entry.name) catch continue;
                try files.append(allocator, .{ .name = entry.name[0..@sizeOf(Key)].*, .size = stat.size, .modified = stat.mtime });
                total +|= stat.size;
            }
        }
        if (total <= max_bytes and files.items.len < max_entries) return;
        std.mem.sort(Existing, files.items, {}, Existing.older);
        var count = files.items.len + 1;
        for (files.items) |file| {
            try cache.directory.deleteFile(&file.name);
            total -= file.size;
            count -= 1;
            if (total <= max_bytes and count <= max_entries) return;
        }
    }
};

pub fn key(path: []const u8, stat: std.fs.File.Stat, stream: ?u32) !Key {
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(path);
    var buffer: [192]u8 = undefined;
    hash.update(try std.fmt.bufPrint(&buffer, "\x00{d}|{d}|{d}|{d}|{?d}", .{ stat.inode, stat.size, stat.mtime, stat.ctime, stream }));
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}
