const std = @import("std");
const builtin = @import("builtin");
const download = @import("download.zig");
const Store = @import("state.zig").Store;

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const directory_name = "yt-dlp-updates";
const lock_name = "yt-dlp-update.lock";
const active_name = "active.json";
const release_base = "https://github.com/yt-dlp/yt-dlp/releases/";
const release_api = "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest";
const asset_name = "yt-dlp_macos";
const max_asset = 96 * 1024 * 1024;

pub const Result = struct {
    status: enum { updated, current },
    version: []const u8,
};

const Slot = enum {
    first,
    second,

    fn filename(slot: Slot) []const u8 {
        return switch (slot) {
            .first => "yt-dlp-1",
            .second => "yt-dlp-2",
        };
    }
};

const Active = struct {
    slot: Slot,
    version: []const u8,
    size: usize,
    sha256: [Sha256.digest_length * 2]u8,
};

fn lock(store: Store) !std.fs.File {
    return store.directory.createFile(lock_name, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .mode = 0o600,
    }) catch |err| switch (err) {
        error.WouldBlock => error.UpdateInProgress,
        else => return err,
    };
}

fn openDirectory(store: Store, create: bool) !std.fs.Dir {
    if (builtin.os.tag != .macos) return error.UpdateUnavailable;
    if (create) {
        std.posix.mkdirat(store.directory.fd, directory_name, 0o700) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    var directory = try store.directory.openDir(directory_name, .{ .iterate = true, .no_follow = true });
    errdefer directory.close();
    const info = try std.posix.fstat(directory.fd);
    if (info.uid != std.posix.geteuid() or info.mode & 0o077 != 0) return error.UpdateDirectoryNotPrivate;
    return directory;
}

pub fn versionOrder(version: []const u8) ?u64 {
    var parts = std.mem.splitScalar(u8, version, '.');
    var result: u64 = 0;
    for ([_]usize{ 4, 2, 2, 0 }, 0..) |width, index| {
        const part = parts.next() orelse return if (width == 0) result * 10_000 else null;
        if ((width != 0 and part.len != width) or part.len == 0 or part.len > 4) return null;
        for (part) |byte| if (!std.ascii.isDigit(byte)) return null;
        const value = std.fmt.parseInt(u16, part, 10) catch return null;
        switch (index) {
            0 => if (value < 2000) return null,
            1 => if (value == 0 or value > 12) return null,
            2 => if (value == 0 or value > 31) return null,
            3 => if (value == 0 or (part.len > 1 and part[0] == '0')) return null,
            else => unreachable,
        }
        result = result * (if (width == 2) @as(u64, 100) else 10_000) + value;
    }
    if (parts.next() != null) return null;
    return result;
}

fn readActive(allocator: Allocator, directory: std.fs.Dir, bundled_order: u64) ?Active {
    const content = directory.readFileAlloc(allocator, active_name, 256) catch return null;
    defer allocator.free(content);
    const active = std.json.parseFromSliceLeaky(Active, allocator, content, .{ .allocate = .alloc_always }) catch return null;
    if ((versionOrder(active.version) orelse return null) <= bundled_order or active.size == 0 or active.size > max_asset) return null;
    const fd = std.posix.openat(directory.fd, active.slot.filename(), .{ .NOFOLLOW = true, .NONBLOCK = true }, 0) catch return null;
    const file: std.fs.File = .{ .handle = fd };
    defer file.close();
    const info = std.posix.fstat(fd) catch return null;
    if (!std.posix.S.ISREG(info.mode) or info.uid != std.posix.geteuid() or info.mode & 0o7077 != 0 or info.mode & 0o500 != 0o500 or info.size != active.size) return null;
    var digest: [Sha256.digest_length]u8 = undefined;
    var hasher = Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var remaining = active.size;
    while (remaining > 0) {
        const count = file.read(buffer[0..@min(remaining, buffer.len)]) catch return null;
        if (count == 0) return null;
        hasher.update(buffer[0..count]);
        remaining -= count;
    }
    if ((file.read(buffer[0..1]) catch return null) != 0) return null;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, &active.sha256)) return null;
    return active;
}

pub fn activePath(allocator: Allocator, store: Store, bundled_version: []const u8) ?[]const u8 {
    if (builtin.os.tag != .macos) return null;
    const bundled_order = versionOrder(bundled_version) orelse return null;
    var directory = openDirectory(store, false) catch return null;
    defer directory.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const active = readActive(arena.allocator(), directory, bundled_order) orelse return null;
    return std.fs.path.join(allocator, &.{ store.path, directory_name, active.slot.filename() }) catch null;
}

pub fn reset(store: Store) !void {
    if (builtin.os.tag != .macos) return error.UpdateUnavailable;
    const guard = try lock(store);
    defer guard.close();
    var directory = openDirectory(store, false) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer directory.close();
    // Keep the slots so a queue that has already resolved an executable can finish.
    directory.deleteFile(active_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

const Release = struct {
    tag_name: []const u8,
    html_url: []const u8,
    draft: bool,
    prerelease: bool,
    immutable: bool,
    assets: []const Asset,

    const Asset = struct {
        name: []const u8,
        state: []const u8,
        size: usize,
        browser_download_url: []const u8,
        digest: ?[]const u8 = null,
    };
};

fn readRelease(allocator: Allocator, bytes: []const u8) !Release {
    const release = std.json.parseFromSliceLeaky(Release, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return error.UnverifiedUpdate;
    if (release.draft or release.prerelease or !release.immutable or versionOrder(release.tag_name) == null) return error.UnverifiedUpdate;
    const url = try std.fmt.allocPrint(allocator, release_base ++ "tag/{s}", .{release.tag_name});
    if (!std.mem.eql(u8, release.html_url, url)) return error.UnverifiedUpdate;
    return release;
}

const VerifiedAsset = struct {
    url: []const u8,
    size: usize,
    sha256: [Sha256.digest_length]u8,
};

fn releaseAsset(allocator: Allocator, release: Release) !VerifiedAsset {
    const url = try std.fmt.allocPrint(allocator, release_base ++ "download/{s}/" ++ asset_name, .{release.tag_name});
    var found: ?VerifiedAsset = null;
    for (release.assets) |asset| {
        if (!std.mem.eql(u8, asset.name, asset_name)) continue;
        if (found != null or !std.mem.eql(u8, asset.state, "uploaded") or asset.size == 0 or asset.size > max_asset or
            !std.mem.eql(u8, asset.browser_download_url, url)) return error.UnverifiedUpdate;
        const digest = asset.digest orelse return error.UnverifiedUpdate;
        const prefix = "sha256:";
        if (digest.len != prefix.len + 2 * Sha256.digest_length or !std.mem.startsWith(u8, digest, prefix)) return error.UnverifiedUpdate;
        var sha256: [Sha256.digest_length]u8 = undefined;
        _ = std.fmt.hexToBytes(&sha256, digest[prefix.len..]) catch return error.UnverifiedUpdate;
        found = .{ .url = url, .size = asset.size, .sha256 = sha256 };
    }
    return found orelse error.UnverifiedUpdate;
}

fn matchesAsset(asset: VerifiedAsset, bytes: []const u8) bool {
    if (bytes.len != asset.size) return false;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.mem.eql(u8, &digest, &asset.sha256);
}

fn containsNativeMachO(bytes: []const u8) bool {
    if (bytes.len < 8) return false;
    const cpu: u32 = switch (builtin.cpu.arch) {
        .x86_64 => 0x0100_0007,
        .aarch64 => 0x0100_000c,
        else => return false,
    };
    const magic = std.mem.readInt(u32, bytes[0..4], .big);
    if (magic == 0xcffa_edfe) return std.mem.readInt(u32, bytes[4..8], .little) == cpu;
    const stride: usize = switch (magic) {
        0xcafe_babe => 20,
        0xcafe_babf => 32,
        else => return false,
    };
    const count = std.mem.readInt(u32, bytes[4..8], .big);
    if (count > (bytes.len - 8) / stride) return false;
    for (0..count) |index| {
        const offset = 8 + index * stride;
        if (std.mem.readInt(u32, bytes[offset..][0..4], .big) == cpu) return true;
    }
    return false;
}

const Deadline = struct {
    timer: *std.time.Timer,
    timeout: u64,

    fn check(context: *const anyopaque) !?download.Interruption {
        const self: *const Deadline = @ptrCast(@alignCast(context));
        return if (self.timer.read() >= self.timeout) .cancel else null;
    }
};

fn boundedCommand(
    allocator: Allocator,
    env: *const std.process.EnvMap,
    argv: []const []const u8,
    buffer: []u8,
    seconds: u64,
) ![]const u8 {
    var output = std.Io.Writer.fixed(buffer);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var timer = try std.time.Timer.start();
    var cancelled: ?download.Interruption = null;
    const deadline: Deadline = .{ .timer = &timer, .timeout = seconds * std.time.ns_per_s };
    const status = try download.runHook(allocator, env, argv, &output, .{
        .log = &discard.writer,
        .stderr = &discard.writer,
        .results_path = "",
        .control = .{ .context = &deadline, .read = Deadline.check, .applied = &cancelled },
    });
    if (status != 0 or cancelled != null) return error.UpdateCommandFailed;
    return output.buffered();
}

fn writeActive(directory: std.fs.Dir, active: Active) !void {
    var buffer: [512]u8 = undefined;
    var receipt = try directory.atomicFile(active_name, .{ .mode = 0o600, .write_buffer = &buffer });
    defer receipt.deinit();
    try std.json.Stringify.value(active, .{}, &receipt.file_writer.interface);
    try receipt.flush();
    try receipt.file_writer.file.sync();
    try receipt.renameIntoPlace();
}

pub fn update(allocator: Allocator, env: *const std.process.EnvMap, store: Store, bundled_version: []const u8) !Result {
    if (builtin.os.tag != .macos) return error.UpdateUnavailable;
    const bundled_order = versionOrder(bundled_version) orelse return error.UpdateUnavailable;
    const guard = try lock(store);
    defer guard.close();
    var directory = try openDirectory(store, true);
    defer directory.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const active = readActive(scratch, directory, bundled_order);
    const current_version = if (active) |installed| installed.version else bundled_version;

    // The release API is authenticated by macOS TLS. Asset bytes must match the
    // immutable upstream release digest before they can become executable.
    const curl = [_][]const u8{
        "/usr/bin/curl",     "-q", "--fail",       "--silent", "--proto", "=https", "--proto-redir", "=https",
        "--connect-timeout", "10", "--user-agent", "Allonsy",
    };
    const metadata = try scratch.alloc(u8, 256 * 1024);
    const receipt = boundedCommand(scratch, env, &(curl ++ [_][]const u8{
        "--header", "Accept: application/vnd.github+json", "--max-time", "20", release_api,
    }), metadata, 21) catch return error.UpdateDownloadFailed;
    const release = try readRelease(scratch, receipt);
    if (versionOrder(release.tag_name).? <= versionOrder(current_version).?) {
        return .{ .status = .current, .version = try allocator.dupe(u8, current_version) };
    }

    const asset = try releaseAsset(scratch, release);
    const payload = try scratch.alloc(u8, asset.size);
    const bytes = boundedCommand(scratch, env, &(curl ++ [_][]const u8{
        "--location", "--max-redirs", "3", "--max-time", "120", asset.url,
    }), payload, 121) catch return error.UpdateDownloadFailed;
    if (!matchesAsset(asset, bytes) or !containsNativeMachO(bytes)) return error.UnverifiedUpdate;

    const slot: Slot = if (active != null and active.?.slot == .first) .second else .first;
    const version = try allocator.dupe(u8, release.tag_name);
    errdefer allocator.free(version);
    try installVerified(scratch, env, directory, store, slot, version, bytes);
    return .{ .status = .updated, .version = version };
}

fn installVerified(
    scratch: Allocator,
    env: *const std.process.EnvMap,
    directory: std.fs.Dir,
    store: Store,
    slot: Slot,
    version: []const u8,
    bytes: []const u8,
) !void {
    const filename = std.fmt.hex(std.crypto.random.int(u64));
    const candidate = try directory.createFile(&filename, .{ .exclusive = true, .mode = 0o600 });
    defer directory.deleteFile(&filename) catch {};
    {
        defer candidate.close();
        try candidate.writeAll(bytes);
        try candidate.chmod(0o500);
        try candidate.sync();
    }
    const staged_path = try std.fs.path.join(scratch, &.{ store.path, directory_name, &filename });
    defer scratch.free(staged_path);
    var version_buffer: [256]u8 = undefined;
    const version_output = boundedCommand(scratch, env, &.{
        staged_path, "--ignore-config", "--no-plugin-dirs", "--version",
    }, &version_buffer, 30) catch return error.UpdateCannotLaunch;
    if (!std.mem.eql(u8, std.mem.trim(u8, version_output, " \r\n"), version)) return error.UpdateCannotLaunch;

    // A running queue keeps its selected executable path across jobs.
    const runner = store.lockRunner() catch |err| switch (err) {
        error.WouldBlock => return error.UpdateQueueActive,
        else => return err,
    };
    defer runner.close();
    try directory.rename(&filename, slot.filename());
    // Persist the executable's directory entry before publishing a selector for it.
    switch (std.posix.errno(std.c.fsync(directory.fd))) {
        .SUCCESS, .INVAL, .OPNOTSUPP => {},
        .IO => return error.InputOutput,
        .NOSPC => return error.NoSpaceLeft,
        .DQUOT => return error.DiskQuota,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    try writeActive(directory, .{
        .slot = slot,
        .version = version,
        .size = bytes.len,
        .sha256 = std.fmt.bytesToHex(digest, .lower),
    });
}

test "release is stable, immutable, and bound to the canonical asset URL and SHA-256" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const metadata =
        \\{"tag_name":"2026.11.23","html_url":"https://github.com/yt-dlp/yt-dlp/releases/tag/2026.11.23",
        \\"draft":false,"prerelease":false,"immutable":true,"assets":[
        \\{"name":"yt-dlp_macos","state":"uploaded","size":3,
        \\"browser_download_url":"https://github.com/yt-dlp/yt-dlp/releases/download/2026.11.23/yt-dlp_macos",
        \\"digest":"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}]}
    ;
    var release = try readRelease(allocator, metadata);
    const asset = try releaseAsset(allocator, release);
    try std.testing.expect(matchesAsset(asset, "abc"));
    try std.testing.expect(!matchesAsset(asset, "abd"));
    try std.testing.expect(!matchesAsset(asset, "ab"));
    var alternate = release.assets[0];
    alternate.browser_download_url = "https://example.org/yt-dlp_macos";
    release.assets = &.{alternate};
    try std.testing.expectError(error.UnverifiedUpdate, releaseAsset(allocator, release));
    alternate = (try readRelease(allocator, metadata)).assets[0];
    release.assets = &.{ alternate, alternate };
    try std.testing.expectError(error.UnverifiedUpdate, releaseAsset(allocator, release));

    const mutable = try std.mem.replaceOwned(u8, allocator, metadata, "\"immutable\":true", "\"immutable\":false");
    try std.testing.expectError(error.UnverifiedUpdate, readRelease(allocator, mutable));
    const candidate = try std.mem.replaceOwned(u8, allocator, metadata, "\"prerelease\":false", "\"prerelease\":true");
    try std.testing.expectError(error.UnverifiedUpdate, readRelease(allocator, candidate));
}

test "updater compares only valid release versions and requires a native executable slice" {
    try std.testing.expect(versionOrder("2026.02.09").? < versionOrder("2026.02.10").?);
    try std.testing.expect(versionOrder("2026.02.10").? < versionOrder("2026.02.10.2").?);
    try std.testing.expect(versionOrder("2026.02.10.9").? < versionOrder("2026.02.10.10").?);
    for ([_][]const u8{ "../2026.02.10", "2026.02.10.01", "2026.02.10/1", "2026.02.10.1.2", "2026.13.10", "2026.2.10" }) |invalid| {
        try std.testing.expect(versionOrder(invalid) == null);
    }
    if (builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    var fat: [48]u8 = @splat(0);
    std.mem.writeInt(u32, fat[0..4], 0xcafe_babe, .big);
    std.mem.writeInt(u32, fat[4..8], 2, .big);
    std.mem.writeInt(u32, fat[8..12], 0x0100_0007, .big);
    std.mem.writeInt(u32, fat[28..32], 0x0100_000c, .big);
    try std.testing.expect(containsNativeMachO(&fat));
    try std.testing.expect(!containsNativeMachO(fat[0..28]));
    try std.testing.expect(!containsNativeMachO("Not an executable"));
}

test "failed yt-dlp activation leaves the working version and reset selects the bundle" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realpathAlloc(allocator, ".");
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    try env.put("XDG_STATE_HOME", root);
    var store = try Store.open(allocator, &env, root);
    defer store.close();
    var directory = try openDirectory(store, true);
    defer directory.close();

    const working = "#!/bin/sh\nprintf '2026.11.23\\n'\n";
    try installVerified(allocator, &env, directory, store, .first, "2026.11.23", working);
    const active = activePath(allocator, store, "2026.11.22") orelse return error.MissingTestUpdate;
    try std.testing.expectEqualStrings("yt-dlp-1", std.fs.path.basename(active));
    try std.testing.expect(activePath(allocator, store, "2026.11.23") == null);

    const wrong_version = "#!/bin/sh\nprintf '2026.11.24\\n'\n";
    try std.testing.expectError(error.UpdateCannotLaunch, installVerified(allocator, &env, directory, store, .second, "2026.11.25", wrong_version));
    {
        const runner = try store.lockRunner();
        defer runner.close();
        try std.testing.expectError(error.UpdateQueueActive, installVerified(allocator, &env, directory, store, .second, "2026.11.24", wrong_version));
    }
    try std.testing.expectEqualStrings(active, activePath(allocator, store, "2026.11.22").?);
    try std.testing.expectEqualStrings(working, try directory.readFileAlloc(allocator, Slot.first.filename(), 256));
    try std.testing.expectError(error.FileNotFound, directory.statFile(Slot.second.filename()));

    try installVerified(allocator, &env, directory, store, .second, "2026.11.24", wrong_version);
    try std.testing.expectEqualStrings("yt-dlp-2", std.fs.path.basename(activePath(allocator, store, "2026.11.22").?));
    try reset(store);
    try std.testing.expect(activePath(allocator, store, "2026.11.22") == null);
    try std.testing.expectEqualStrings(wrong_version, try directory.readFileAlloc(allocator, Slot.second.filename(), 256));

    try installVerified(allocator, &env, directory, store, .first, "2026.11.23", working);
    try std.testing.expectEqual(working.len, wrong_version.len);
    const corrupt = try directory.createFile("corrupt", .{ .mode = 0o700 });
    defer corrupt.close();
    try corrupt.writeAll(wrong_version);
    try corrupt.chmod(0o500);
    try directory.rename("corrupt", Slot.first.filename());
    try std.testing.expect(activePath(allocator, store, "2026.11.22") == null);
}
