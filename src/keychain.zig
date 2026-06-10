const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const docker = @import("docker.zig"); // za run() helper

const service = "vpnsw";

/// Vrati lozinku iz macOS Keychain-a, ili null ako ne postoji.
pub fn get(ctx: Ctx, account: []const u8) !?[]u8 {
    const res = try docker.run(ctx, &.{
        "security", "find-generic-password", "-s", service, "-a", account, "-w",
    });
    if (!res.ok) return null;
    const trimmed = std.mem.trimEnd(u8, res.stdout, "\n");
    return try ctx.arena.dupe(u8, trimmed);
}

pub fn set(ctx: Ctx, account: []const u8, password: []const u8) !void {
    const res = try docker.run(ctx, &.{
        "security", "add-generic-password", "-U", "-s", service, "-a", account, "-w", password,
    });
    if (!res.ok) {
        std.debug.print("security add-generic-password nije uspeo: {s}\n", .{res.stderr});
        return error.KeychainWriteFailed;
    }
}
