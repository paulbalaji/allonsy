const std = @import("std");
const builtin = @import("builtin");
const download = @import("download.zig");
const App = @import("workflow.zig").App;

const Status = struct {
    platform: enum { macos, windows, linux },
    manager_available: bool,
    missing: []const []const u8,
};

pub fn status(app: App) !Status {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const tools = .{
        .{ "yt-dlp", download.findYtDlp(app.allocator, app.env, app.home, &discard.writer) },
        .{ "FFmpeg", download.findFfmpeg(app.allocator, app.env, &discard.writer) },
        .{ "ffprobe", download.findFfprobe(app.allocator, app.env, &discard.writer) },
        .{ "Deno", download.findDeno(app.allocator, app.env, &discard.writer) },
    };
    var missing: std.ArrayList([]const u8) = .empty;
    inline for (tools) |tool| {
        if (tool[1]) |_| {} else |err| switch (err) {
            error.MissingProgram => try missing.append(app.allocator, tool[0]),
            else => return err,
        }
    }
    return .{
        .platform = switch (builtin.os.tag) {
            .macos => .macos,
            .windows => .windows,
            else => .linux,
        },
        .manager_available = try download.findPackageManager(app.allocator, app.env) != null,
        .missing = missing.items,
    };
}

fn installPackage(app: App, argv: []const []const u8, name: []const u8) !void {
    // Package managers own network retries and may ask for approval in an OS dialog.
    // Their output stays off the engine's JSON stdout.
    var child = std.process.Child.init(argv, app.allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    child.env_map = app.env;
    const term = try child.spawnAndWait();
    if (term != .Exited or term.Exited != 0) {
        try app.stderr.print("Could not install {s}. Check your package manager, then try again.", .{name});
        return error.SetupInstallFailed;
    }
}

pub fn install(app: App) !Status {
    const manager = try download.findPackageManager(app.allocator, app.env) orelse return error.SetupManagerUnavailable;
    const lock = app.store.directory.createFile("setup.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    }) catch |err| switch (err) {
        error.WouldBlock => return error.SetupInProgress,
        else => return err,
    };
    defer lock.close();
    const current = try status(app);
    if (current.missing.len == 0) return current;

    // ffprobe ships with FFmpeg. Install each missing package at most once.
    const packages = [_]struct { tools: []const []const u8, brew: []const u8, winget: []const u8 }{
        .{ .tools = &.{"yt-dlp"}, .brew = "yt-dlp", .winget = "yt-dlp.yt-dlp" },
        .{ .tools = &.{ "FFmpeg", "ffprobe" }, .brew = "ffmpeg", .winget = "Gyan.FFmpeg" },
        .{ .tools = &.{"Deno"}, .brew = "deno", .winget = "DenoLand.Deno" },
    };
    for (packages) |package| {
        var needed = false;
        for (current.missing) |missing| {
            for (package.tools) |name| needed = needed or std.mem.eql(u8, missing, name);
        }
        if (!needed) continue;
        switch (builtin.os.tag) {
            .macos => try installPackage(app, &.{ manager, "install", package.brew }, package.brew),
            .windows => try installPackage(app, &.{ manager, "install", "--exact", "--id", package.winget, "--source", "winget", "--no-upgrade", "--disable-interactivity", "--accept-package-agreements", "--accept-source-agreements" }, package.winget),
            else => unreachable,
        }
    }
    return status(app);
}

pub fn openGuide(app: App) !void {
    const url = switch (builtin.os.tag) {
        .macos => "https://docs.brew.sh/Installation",
        .windows => "https://learn.microsoft.com/windows/package-manager/winget/",
        else => "https://allonsy.download/#install",
    };
    if (builtin.os.tag == .windows) {
        if (try @import("windows.zig").openPath(app.allocator, url, false) != 0) return error.OpenSetupGuideFailed;
        return;
    }
    var opener = std.process.Child.init(&.{ if (builtin.os.tag == .macos) "/usr/bin/open" else "xdg-open", url }, app.allocator);
    opener.stdin_behavior = .Ignore;
    opener.stdout_behavior = .Ignore;
    opener.stderr_behavior = .Ignore;
    const term = try opener.spawnAndWait();
    if (term != .Exited or term.Exited != 0) return error.OpenSetupGuideFailed;
}
