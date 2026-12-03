const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = switch (builtin.os.tag) {
            .macos => .{
                // Build against the bundled SDK rather than the build machine's OS version.
                .os_tag = .macos,
                .os_version_min = .{ .semver = .{ .major = 11, .minor = 0, .patch = 0 } },
            },
            .windows => .{ .abi = .gnu },
            else => .{},
        },
    });
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = b.standardOptimizeOption(.{}),
        .link_libc = true,
    });
    const exe = b.addExecutable(.{ .name = "allonsy", .root_module = module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run Allonsy").dependOn(&run.step);

    const test_step = b.step("test", "Run unit and CLI tests");
    const unit_tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    test_step.dependOn(&unit_tests.step);

    const smoke = b.addSystemCommand(&.{ "bash", "tests/cli.sh" });
    smoke.addArtifactArg(exe);
    test_step.dependOn(&smoke.step);
}
