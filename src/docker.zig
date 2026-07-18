const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;

pub const Result = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,
};

/// Pokrene komandu, sačeka, vrati stdout/stderr.
pub fn run(ctx: Ctx, argv: []const []const u8) !Result {
    const res = try std.process.run(ctx.arena, ctx.io, .{ .argv = argv });
    const ok = switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .ok = ok, .stdout = res.stdout, .stderr = res.stderr };
}

/// Pokrene komandu sa nasleđenim stdio (za `docker logs -f`, `docker build`...).
pub fn runInherit(ctx: Ctx, argv: []const []const u8) !u8 {
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(ctx.io);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

/// Pokrene komandu i upiše `input` na njen stdin (za slanje kredencijala u kontejner).
pub fn runWithStdin(ctx: Ctx, argv: []const []const u8, input: []const u8) !bool {
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    try child.stdin.?.writeStreamingAll(ctx.io, input);
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    const term = try child.wait(ctx.io);
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Pokrene komandu sa nasleđenim stdin/stderr, a stdout preusmeri u `out_file`.
/// Za `openconnect --authenticate`: browser/cert prompti idu na stderr (vidljivi
/// korisniku), a COOKIE/HOST/FINGERPRINT blok na stdout (hvatamo ga u fajl).
pub fn runStdoutToFile(ctx: Ctx, argv: []const []const u8, out_file: std.Io.File) !u8 {
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .{ .file = out_file },
        .stderr = .inherit,
    });
    const term = try child.wait(ctx.io);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

pub fn containerName(ctx: Ctx, client: []const u8) ![]u8 {
    return std.fmt.allocPrint(ctx.arena, "vpnsw-{s}", .{client});
}

pub const ContainerState = enum { running, exited, missing };

pub fn containerState(ctx: Ctx, name: []const u8) !ContainerState {
    const res = try run(ctx, &.{ "docker", "inspect", "--format", "{{.State.Running}}", name });
    if (!res.ok) return .missing;
    const out = std.mem.trim(u8, res.stdout, " \n\r\t");
    return if (std.mem.eql(u8, out, "true")) .running else .exited;
}

pub fn imageExists(ctx: Ctx, tag: []const u8) !bool {
    const res = try run(ctx, &.{ "docker", "image", "inspect", tag });
    return res.ok;
}
