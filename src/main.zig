const std = @import("std");
const cli = @import("cli.zig");
const download = @import("download.zig");
const paths = @import("paths.zig");
const workflow = @import("workflow.zig");

pub fn main() u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var stderr = std.fs.File.stderr().writerStreaming(&.{});
    return run(arena.allocator(), &stderr.interface) catch |err| {
        if (err != error.MissingProgram and err != error.Reported) {
            stderr.interface.print("allonsy: {s}\n", .{@errorName(err)}) catch {};
        }
        return 1;
    };
}

fn run(allocator: std.mem.Allocator, stderr: *std.Io.Writer) !u8 {
    const args = try std.process.argsAlloc(allocator);
    const action = try cli.parse(allocator, args[1..]);
    // Batch reports without delaying live download, hook or diagnostic output.
    var buffer: [4096]u8 = undefined;
    const batch = action == .library or (action == .queue and action.queue == .list);
    var output = std.fs.File.stdout().writerStreaming(if (batch) &buffer else &.{});
    const stdout = &output.interface;
    switch (action) {
        .help => |help| {
            try stdout.writeAll(help);
            return 0;
        },
        .version => {
            try stdout.writeAll(cli.version);
            return 0;
        },
        .invalid => |message| {
            try stderr.writeAll(cli.usage);
            try stderr.print("allonsy: error: {s}\n", .{message});
            return 2;
        },
        else => {},
    }

    const env = try std.process.getEnvMap(allocator);
    const home = try paths.homeDirectory(allocator, &env);
    switch (action) {
        .formats, .playlist => |source| {
            const tools = try download.findPrograms(allocator, &env, home, stderr);
            return download.run(allocator, &env, tools, "", &.{source}, .{
                .inspection = if (action == .formats) .formats else .playlist,
            }, stdout, null);
        },
        .doctor => {
            try stdout.writeAll(cli.version);
            const tools = try download.findPrograms(allocator, &env, home, stderr);
            for ([_][]const u8{ tools.yt_dlp, tools.ffmpeg, tools.deno }, [_][]const u8{ "--version", "-version", "--version" }) |tool, version_flag| {
                try stdout.print("\n{s}\n", .{tool});
                const status = try workflow.runProcess(allocator, &env, &.{ tool, version_flag });
                if (status != 0) return status;
            }
            return 0;
        },
        else => {},
    }

    var app = try workflow.App.init(allocator, &env, home, stdout, stderr);
    defer app.store.close();
    const status = try switch (action) {
        .download => |request| app.downloadNow(request),
        .queue => |command| app.queue(command),
        .library => |command| app.library(command),
        .profile => |command| app.profile(command),
        .subscription => |command| app.subscription(command),
        .backup => |command| app.backup(command),
        else => unreachable,
    };
    try stdout.flush();
    return status;
}

test {
    _ = cli;
    _ = download;
    _ = @import("library.zig");
    _ = paths;
    _ = workflow;
    _ = @import("state.zig");
}
