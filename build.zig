const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "vpnsw",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run vpnsw");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // `zig build release` — ReleaseSafe binarni za oba macOS arch-a u
    // zig-out/release/, plus universal `vpnsw` (lipo) za GitHub Release.
    const release_step = b.step("release", "Build macOS release binaries (arm64 + x86_64 + universal)");
    const release_targets = [_]struct { query: std.Target.Query, name: []const u8 }{
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .name = "vpnsw-macos-arm64" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos }, .name = "vpnsw-macos-x86_64" },
    };
    const lipo = b.addSystemCommand(&.{ "lipo", "-create", "-output" });
    lipo.addArg(b.getInstallPath(.{ .custom = "release" }, "vpnsw"));
    for (release_targets) |rt| {
        const rel_exe = b.addExecutable(.{
            .name = "vpnsw",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = b.resolveTargetQuery(rt.query),
                .optimize = .ReleaseSafe,
            }),
        });
        const inst = b.addInstallArtifact(rel_exe, .{
            .dest_dir = .{ .override = .{ .custom = "release" } },
            .dest_sub_path = rt.name,
        });
        lipo.step.dependOn(&inst.step);
        lipo.addArg(b.getInstallPath(.{ .custom = "release" }, rt.name));
    }
    release_step.dependOn(&lipo.step);
}
