const std = @import("std");

pub fn print(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [8192]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    std.Io.File.stdout().writeStreamingAll(io, s) catch {};
}

pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt, args);
}

fn readLine(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    const stdin = std.Io.File.stdin();
    var line: std.ArrayList(u8) = .empty;
    var byte: [1]u8 = undefined;
    while (true) {
        const n = stdin.readStreaming(io, &.{&byte}) catch break;
        if (n == 0) break;
        if (byte[0] == '\n') break;
        if (byte[0] == '\r') continue;
        try line.append(allocator, byte[0]);
    }
    return line.toOwnedSlice(allocator);
}

/// Prompt sa vidljivim unosom (za OTP kodove).
pub fn prompt(io: std.Io, allocator: std.mem.Allocator, label: []const u8) ![]u8 {
    std.debug.print("{s}", .{label});
    return readLine(io, allocator);
}

/// Prompt bez echo-a (za lozinke).
pub fn promptHidden(io: std.Io, allocator: std.mem.Allocator, label: []const u8) ![]u8 {
    const stdin = std.Io.File.stdin();
    std.debug.print("{s}", .{label});

    const old = std.posix.tcgetattr(stdin.handle) catch {
        // nije TTY (pipe) — čitaj normalno
        return readLine(io, allocator);
    };
    var raw = old;
    raw.lflag.ECHO = false;
    try std.posix.tcsetattr(stdin.handle, .FLUSH, raw);
    defer std.posix.tcsetattr(stdin.handle, .FLUSH, old) catch {};

    const line = try readLine(io, allocator);
    std.debug.print("\n", .{});
    return line;
}
