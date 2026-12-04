const std = @import("std");
const builtin = @import("builtin");
const download = @import("download.zig");
const App = @import("workflow.zig").App;

const Status = struct {
    platform: enum { macos, windows, linux },
    manager_available: bool,
    missing: []const []const u8,
    bundled_tools: bool = false,
    bundled_yt_dlp: ?[]const u8 = null,
};

pub fn status(app: App) !Status {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var missing: std.ArrayList([]const u8) = .empty;
    if (app.bundled) |bundle| {
        for ([_][]const u8{ "yt-dlp", "ffmpeg", "ffprobe", "deno" }) |name| {
            _ = bundle.find(app.allocator, name, &discard.writer) catch |err| switch (err) {
                error.MissingBundledProgram => {
                    try missing.append(app.allocator, name);
                    continue;
                },
                else => return err,
            };
        }
        return .{
            .platform = .macos,
            .manager_available = false,
            .missing = missing.items,
            .bundled_tools = true,
            .bundled_yt_dlp = bundle.yt_dlp_version,
        };
    }
    const tools = .{
        .{ "yt-dlp", download.findYtDlp(app.allocator, app.env, app.home, &discard.writer) },
        .{ "FFmpeg", download.findFfmpeg(app.allocator, app.env, &discard.writer) },
        .{ "ffprobe", download.findFfprobe(app.allocator, app.env, &discard.writer) },
        .{ "Deno", download.findDeno(app.allocator, app.env, &discard.writer) },
    };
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

const Package = struct {
    tools: []const []const u8,
    brew: []const u8,
    winget: []const u8,

    fn needed(self: Package, missing: []const []const u8) bool {
        for (self.tools) |tool| {
            for (missing) |name| if (std.mem.eql(u8, tool, name)) return true;
        }
        return false;
    }
};

const packages = [_]Package{
    .{ .tools = &.{"yt-dlp"}, .brew = "yt-dlp", .winget = "yt-dlp.yt-dlp" },
    .{ .tools = &.{ "FFmpeg", "ffprobe" }, .brew = "ffmpeg", .winget = "Gyan.FFmpeg" },
    .{ .tools = &.{"Deno"}, .brew = "deno", .winget = "DenoLand.Deno" },
};

const ManagerStream = enum { stdout, stderr };
const Tail = struct {
    bytes: [16 * 1024]u8 = undefined,
    len: usize = 0,
    truncated: bool = false,

    fn append(self: *Tail, input: []const u8) void {
        if (input.len == 0) return;
        const suffix = input[input.len -| self.bytes.len..];
        const keep = @min(self.len, self.bytes.len - suffix.len);
        self.truncated = self.truncated or keep != self.len or suffix.len != input.len;
        std.mem.copyForwards(u8, self.bytes[0..keep], self.bytes[self.len - keep .. self.len]);
        @memcpy(self.bytes[keep..][0..suffix.len], suffix);
        self.len = keep + suffix.len;
    }

    fn text(self: *const Tail) []const u8 {
        const raw = self.bytes[0..self.len];
        // A truncated stream can begin partway through a UTF-8 code point.
        const start = if (self.truncated) std.mem.indexOfScalar(u8, raw, '\n') orelse return "" else 0;
        return std.mem.trim(u8, raw[start..], " \t\r\n");
    }
};

const ManagerResult = struct {
    term: std.process.Child.Term = undefined,
    streams: std.enums.EnumArray(ManagerStream, Tail) = .initFill(.{}),

    fn success(self: *const ManagerResult) bool {
        return self.term == .Exited and self.term.Exited == 0;
    }
};

fn runManager(allocator: std.mem.Allocator, env: *const std.process.EnvMap, argv: []const []const u8) !ManagerResult {
    // Drain both streams, even if a long-running package manager exceeds the diagnostic buffer.
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    child.env_map = env;
    if (builtin.os.tag == .windows) child.create_no_window = true;
    try child.spawn();
    errdefer _ = child.kill() catch {};
    try child.waitForSpawn();
    var output: ManagerResult = .{};
    var poller = std.Io.poll(allocator, ManagerStream, .{ .stdout = child.stdout.?, .stderr = child.stderr.? });
    defer poller.deinit();
    while (true) {
        const open = try poller.poll();
        for (std.enums.values(ManagerStream)) |stream| {
            const reader = poller.reader(stream);
            output.streams.getPtr(stream).append(reader.buffered());
            reader.tossBuffered();
        }
        if (!open) break;
    }
    output.term = try child.wait();
    return output;
}

fn brewEnvironment(allocator: std.mem.Allocator, original: *const std.process.EnvMap) !std.process.EnvMap {
    var env = std.process.EnvMap.init(allocator);
    errdefer env.deinit();
    var iterator = original.iterator();
    while (iterator.next()) |item| try env.put(item.key_ptr.*, item.value_ptr.*);
    for ([_][]const u8{
        "HOMEBREW_NO_INSTALL_UPGRADE",
        "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK",
        "HOMEBREW_NO_INSTALL_CLEANUP",
        "HOMEBREW_NO_AUTO_UPDATE",
        "HOMEBREW_NO_COLOR",
    }) |name| try env.put(name, "1");
    return env;
}

const BrewPlan = enum { install, changes_installed, unknown };

fn brewPlan(output: *const ManagerResult) BrewPlan {
    var installs = false;
    for (std.enums.values(ManagerStream)) |stream| {
        const tail = output.streams.getPtrConst(stream);
        const text = tail.text();
        if (tail.truncated or !std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return .unknown;
        for ([_][]const u8{ "Would upgrade", "Would reinstall", "Would uninstall", " -> " }) |change| {
            if (std.ascii.indexOfIgnoreCase(text, change) != null) return .changes_installed;
        }
        installs = installs or std.ascii.indexOfIgnoreCase(text, "Would install") != null;
    }
    return if (installs) .install else .unknown;
}

fn checkResult(app: App, name: []const u8, result: *const ManagerResult) !void {
    if (result.success()) return;
    const code: u32 = switch (result.term) {
        inline else => |value| value,
    };
    try app.stderr.print("Could not install {s} ({s} {d}).\n", .{ name, @tagName(result.term), code });
    for ([_]ManagerStream{ .stderr, .stdout }) |stream| {
        const details = result.streams.getPtrConst(stream).text();
        if (details.len == 0 or !std.unicode.utf8ValidateSlice(details) or std.mem.indexOfScalar(u8, details, 0) != null) continue;
        try app.stderr.print("{s}\n", .{details});
        break;
    }
    return error.SetupInstallFailed;
}

fn installPackage(app: App, env: *const std.process.EnvMap, manager: []const u8, package: Package) !void {
    switch (builtin.os.tag) {
        .macos => {
            // NO_INSTALL_UPGRADE guards the named formula. Homebrew may still upgrade
            // an installed dependency to satisfy a new formula's bottle requirements.
            const check = try runManager(app.allocator, env, &.{ manager, "install", "--dry-run", "--formula", package.brew });
            try checkResult(app, package.brew, &check);
            switch (brewPlan(&check)) {
                .install => {},
                .changes_installed => {
                    try app.stderr.print("Homebrew would change an installed package to install {s}. Review the dependencies in Homebrew, then check again.\n", .{package.brew});
                    return error.SetupInstallFailed;
                },
                .unknown => {
                    try app.stderr.print("Homebrew did not confirm a missing-only installation for {s}. Check its existing installation, then check again.\n", .{package.brew});
                    return error.SetupInstallFailed;
                },
            }
            const result = try runManager(app.allocator, env, &.{ manager, "install", "--formula", package.brew });
            try checkResult(app, package.brew, &result);
        },
        .windows => {
            const result = try runManager(app.allocator, env, &.{ manager, "install", "--exact", "--id", package.winget, "--source", "winget", "--no-upgrade", "--disable-interactivity", "--accept-package-agreements", "--accept-source-agreements" });
            try checkResult(app, package.winget, &result);
        },
        else => unreachable,
    }
}

pub fn install(app: App) !Status {
    if (app.bundled != null) return error.BundledSetupUnavailable;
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
    var current = try status(app);
    if (current.missing.len == 0) return current;

    var homebrew_env: std.process.EnvMap = if (builtin.os.tag == .macos) try brewEnvironment(app.allocator, app.env) else undefined;
    defer if (builtin.os.tag == .macos) homebrew_env.deinit();
    const env = if (builtin.os.tag == .macos) &homebrew_env else app.env;
    var failed = false;
    for (packages) |package| {
        if (!package.needed(current.missing)) continue;
        installPackage(app, env, manager, package) catch |err| switch (err) {
            error.SetupInstallFailed => failed = true,
            error.OutOfMemory, error.WriteFailed => return err,
            else => {
                const name = if (builtin.os.tag == .macos) package.brew else package.winget;
                try app.stderr.print("Could not launch setup for {s} ({s}).\n", .{ name, @errorName(err) });
                failed = true;
            },
        };
        current = try status(app);
    }
    if (failed and current.missing.len != 0) return error.SetupInstallFailed;
    return current;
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

test "setup selects only packages with missing tools" {
    const partial = &.{ "yt-dlp", "ffprobe", "Deno" };
    const after_downloader = &.{"ffprobe"};
    try std.testing.expect(packages[0].needed(partial));
    try std.testing.expect(!packages[0].needed(after_downloader));
    try std.testing.expect(packages[1].needed(after_downloader));
    try std.testing.expect(!packages[1].needed(&.{}));
    try std.testing.expect(!packages[2].needed(after_downloader));
}

test "Homebrew plans exclude changes to installed packages" {
    var plan: ManagerResult = .{};
    try std.testing.expectEqual(.unknown, brewPlan(&plan));
    plan.streams.getPtr(.stdout).append("==> Would install 1 formula:\ndeno 2.9.8\n");
    try std.testing.expectEqual(.install, brewPlan(&plan));
    plan.streams.getPtr(.stderr).append("==> Would upgrade 2 dependencies for deno:\nxz 5.8.4 -> 5.8.5\n");
    try std.testing.expectEqual(.changes_installed, brewPlan(&plan));
    plan.streams.getPtr(.stderr).* = .{};
    plan.streams.getPtr(.stdout).truncated = true;
    try std.testing.expectEqual(.unknown, brewPlan(&plan));
}

test "package manager keeps its exit and diagnostic after large output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var original = std.process.EnvMap.init(allocator);
    defer original.deinit();
    try original.put("PATH", "/bin:/usr/bin");
    var env = try brewEnvironment(allocator, &original);
    defer env.deinit();
    try std.testing.expectEqualStrings("/bin:/usr/bin", env.get("PATH").?);
    try std.testing.expect(original.get("HOMEBREW_NO_INSTALL_UPGRADE") == null);
    try std.testing.expectEqualStrings("1", env.get("HOMEBREW_NO_INSTALL_UPGRADE").?);
    try std.testing.expectEqualStrings("1", env.get("HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK").?);
    try std.testing.expectEqualStrings("1", env.get("HOMEBREW_NO_INSTALL_CLEANUP").?);

    const result = try runManager(allocator, &env, &.{ "/bin/sh", "-c", "printf '%020000d\\nstate kept\\n' 0; printf 'network failed\\n' >&2; exit 9" });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 9 }, result.term);
    try std.testing.expect(result.streams.getPtrConst(.stdout).truncated);
    try std.testing.expectEqualStrings("state kept", result.streams.getPtrConst(.stdout).text());
    try std.testing.expectEqualStrings("network failed", result.streams.getPtrConst(.stderr).text());
}
