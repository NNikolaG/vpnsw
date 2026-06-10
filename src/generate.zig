const std = @import("std");
const config = @import("config.zig");

/// PAC fajl: hostname paterni idu kroz shExpMatch, CIDR opsezi kroz isInNet.
/// Browser mora da koristi remote DNS kroz SOCKS5 (Firefox: "Proxy DNS when
/// using SOCKS v5") da bi interni hostname-ovi uopšte rezolvovali.
pub fn pac(allocator: std.mem.Allocator, clients: []const config.Client) ![]u8 {
    var out: std.ArrayList(u8) = .empty;

    try out.appendSlice(allocator,
        \\// generisao vpnsw — ne menjaj ručno
        \\function FindProxyForURL(url, host) {
        \\
    );
    for (clients) |c| {
        if (c.hosts.len == 0) continue;
        try out.print(allocator, "    // {s}\n", .{c.name});
        for (c.hosts) |h| {
            if (std.mem.indexOfScalar(u8, h, '/')) |slash| {
                const net = h[0..slash];
                const prefix = try std.fmt.parseInt(u6, h[slash + 1 ..], 10);
                const mask = prefixToMask(prefix);
                try out.print(
                    allocator,
                    "    if (isInNet(host, \"{s}\", \"{d}.{d}.{d}.{d}\")) return \"SOCKS5 127.0.0.1:{d}\";\n",
                    .{ net, mask[0], mask[1], mask[2], mask[3], c.socks_port },
                );
            } else {
                try out.print(
                    allocator,
                    "    if (shExpMatch(host, \"{s}\")) return \"SOCKS5 127.0.0.1:{d}\";\n",
                    .{ h, c.socks_port },
                );
            }
        }
    }
    try out.appendSlice(allocator,
        \\    return "DIRECT";
        \\}
        \\
    );
    return out.toOwnedSlice(allocator);
}

fn prefixToMask(prefix: u6) [4]u8 {
    const bits: u32 = if (prefix == 0) 0 else @as(u32, 0xffffffff) << @intCast(32 - @as(u32, prefix));
    return .{
        @intCast(bits >> 24 & 0xff),
        @intCast(bits >> 16 & 0xff),
        @intCast(bits >> 8 & 0xff),
        @intCast(bits & 0xff),
    };
}

/// ssh_config blokovi: hostname paterni (ne CIDR) dobijaju ProxyCommand kroz SOCKS.
pub fn sshConfig(allocator: std.mem.Allocator, clients: []const config.Client) ![]u8 {
    var out: std.ArrayList(u8) = .empty;

    try out.appendSlice(allocator, "# generisao vpnsw — uključi sa: Include ~/.config/vpnsw/ssh_config\n");
    for (clients) |c| {
        var has_pattern = false;
        for (c.hosts) |h| {
            if (std.mem.indexOfScalar(u8, h, '/') == null) {
                if (!has_pattern) {
                    try out.print(allocator, "\n# {s}\nHost", .{c.name});
                    has_pattern = true;
                }
                try out.print(allocator, " {s}", .{h});
            }
        }
        if (has_pattern) {
            try out.print(allocator, "\n    ProxyCommand nc -X 5 -x 127.0.0.1:{d} %h %p\n", .{c.socks_port});
        }
    }
    return out.toOwnedSlice(allocator);
}

test "pac generates socks rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const clients = [_]config.Client{.{
        .name = "acme",
        .vpn = .{ .protocol = .fortinet },
        .socks_port = 1081,
        .hosts = &.{ "wms.acme.internal", "10.0.5.0/24" },
    }};
    const out = try pac(arena.allocator(), &clients);
    try std.testing.expect(std.mem.indexOf(u8, out, "shExpMatch(host, \"wms.acme.internal\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "isInNet(host, \"10.0.5.0\", \"255.255.255.0\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "SOCKS5 127.0.0.1:1081") != null);
}

test "ssh config skips cidr entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const clients = [_]config.Client{.{
        .name = "acme",
        .vpn = .{ .protocol = .fortinet },
        .socks_port = 1081,
        .hosts = &.{ "wms.acme.internal", "10.0.5.0/24" },
    }};
    const out = try sshConfig(arena.allocator(), &clients);
    try std.testing.expect(std.mem.indexOf(u8, out, "Host wms.acme.internal\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "10.0.5.0/24") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "-x 127.0.0.1:1081") != null);
}

test "prefix to mask" {
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 0 }, prefixToMask(24));
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 0 }, prefixToMask(8));
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, prefixToMask(32));
}
