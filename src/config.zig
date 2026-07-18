const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;

pub const VpnProtocol = enum {
    openvpn,
    wireguard,
    fortinet,
    gp,
    /// GlobalProtect sa Azure AD / Microsoft SAML SSO (browser + number-matching
    /// MFA). Login se radi na hostu (openconnect --authenticate), a u kontejner
    /// ide samo dobijeni cookie — nema lozinke ni OTP-a. Vidi entrypoint.sh.
    gp_saml,
    anyconnect,

    pub fn needsConfigFile(self: VpnProtocol) bool {
        return self == .openvpn or self == .wireguard;
    }

    /// Da li se na hostu prikuplja lozinka (Keychain) + OTP. gp_saml ne — on
    /// koristi SAML cookie umesto lozinke; wireguard nema interaktivni auth.
    pub fn needsCredentials(self: VpnProtocol) bool {
        return self != .wireguard and self != .gp_saml;
    }

    /// gp_saml: SAML login na hostu daje cookie koji se prosleđuje kontejneru.
    pub fn usesSaml(self: VpnProtocol) bool {
        return self == .gp_saml;
    }
};

pub const OtpMode = enum {
    /// OTP se šalje kao drugi red / drugi faktor (openconnect token prompt)
    separate,
    /// OTP se nadovezuje na lozinku (password+OTP u jednom polju)
    append,
    /// Nema OTP-a
    none,
};

pub const Forward = struct {
    /// localhost port na hostu (i u kontejneru)
    local: u16,
    /// "host:port" u klijentskoj mreži
    remote: []const u8,
};

pub const Vpn = struct {
    protocol: VpnProtocol,
    /// VPN gateway za openconnect protokole (fortinet/gp/anyconnect)
    server: []const u8 = "",
    username: []const u8 = "",
    /// Putanja do .ovpn / wireguard .conf fajla (openvpn/wireguard)
    config: []const u8 = "",
    otp_mode: OtpMode = .separate,
};

pub const Client = struct {
    name: []const u8,
    vpn: Vpn,
    socks_port: u16,
    forwards: []const Forward = &.{},
    /// hostname paterni i CIDR opsezi za PAC/ssh-config generatore,
    /// npr. "wms.acme.internal", "*.acme.local", "10.0.5.0/24"
    hosts: []const []const u8 = &.{},
};

pub const LoadError = error{
    ConfigDirMissing,
    ParseFailed,
    PortCollision,
    NameMismatch,
};

pub fn configDir(ctx: Ctx) ![]u8 {
    return std.fs.path.join(ctx.arena, &.{ ctx.home, ".config", "vpnsw", "clients" });
}

/// Učitava sve klijente iz ~/.config/vpnsw/clients/*.zon.
pub fn loadAll(ctx: Ctx) ![]Client {
    const dir_path = try configDir(ctx);
    var dir = std.Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return LoadError.ConfigDirMissing,
        else => return err,
    };
    defer dir.close(ctx.io);

    var clients: std.ArrayList(Client) = .empty;
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zon")) continue;
        const client = try loadFile(ctx, dir, try ctx.arena.dupe(u8, entry.name));
        try clients.append(ctx.arena, client);
    }

    const slice = try clients.toOwnedSlice(ctx.arena);
    std.mem.sort(Client, slice, {}, struct {
        fn lt(_: void, a: Client, b: Client) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    try validate(ctx.arena, slice);
    return slice;
}

pub fn loadOne(ctx: Ctx, name: []const u8) !Client {
    const clients = try loadAll(ctx);
    for (clients) |c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return error.FileNotFound;
}

fn loadFile(ctx: Ctx, dir: std.Io.Dir, file_name: []const u8) !Client {
    const source = try dir.readFileAllocOptions(
        ctx.io,
        file_name,
        ctx.arena,
        .limited(1024 * 1024),
        .of(u8),
        0,
    );
    var diag: std.zon.parse.Diagnostics = .{};
    const client = std.zon.parse.fromSliceAlloc(Client, ctx.arena, source, &diag, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            std.debug.print("greška u {s}: {f}\n", .{ file_name, diag });
            return LoadError.ParseFailed;
        },
    };
    // ime klijenta mora da se slaže sa imenom fajla — sprečava copy/paste zabune
    const stem = file_name[0 .. file_name.len - ".zon".len];
    if (!std.mem.eql(u8, client.name, stem)) {
        std.debug.print("{s}: .name = \"{s}\" se ne slaže sa imenom fajla\n", .{ file_name, client.name });
        return LoadError.NameMismatch;
    }
    return client;
}

fn validate(allocator: std.mem.Allocator, clients: []const Client) !void {
    // skupi sve (port, klijent) parove pa traži duplikate
    const Entry = struct { port: u16, owner: []const u8 };
    var entries: std.ArrayList(Entry) = .empty;
    for (clients) |c| {
        try entries.append(allocator, .{ .port = c.socks_port, .owner = c.name });
        for (c.forwards) |f| {
            try entries.append(allocator, .{ .port = f.local, .owner = c.name });
        }
    }
    for (entries.items, 0..) |a, i| {
        for (entries.items[i + 1 ..]) |b| {
            if (a.port == b.port) {
                std.debug.print(
                    "kolizija porta {d} između \"{s}\" i \"{s}\"\n",
                    .{ a.port, a.owner, b.owner },
                );
                return LoadError.PortCollision;
            }
        }
    }
}

test "parse minimal client" {
    const src: [:0]const u8 =
        \\.{
        \\    .name = "acme",
        \\    .vpn = .{ .protocol = .fortinet, .server = "vpn.acme.com", .username = "nikola" },
        \\    .socks_port = 1081,
        \\    .forwards = .{ .{ .local = 15433, .remote = "10.0.5.12:1433" } },
        \\    .hosts = .{ "wms.acme.internal", "10.0.5.0/24" },
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c = try std.zon.parse.fromSliceAlloc(Client, arena.allocator(), src, null, .{});
    try std.testing.expectEqualStrings("acme", c.name);
    try std.testing.expectEqual(VpnProtocol.fortinet, c.vpn.protocol);
    try std.testing.expectEqual(@as(u16, 1081), c.socks_port);
    try std.testing.expectEqual(@as(usize, 1), c.forwards.len);
    try std.testing.expectEqual(OtpMode.separate, c.vpn.otp_mode);
}

test "gp_saml ne traži kredencijale i nije config-file protokol" {
    try std.testing.expect(!VpnProtocol.gp_saml.needsCredentials());
    try std.testing.expect(!VpnProtocol.gp_saml.needsConfigFile());
    try std.testing.expect(VpnProtocol.gp_saml.usesSaml());
    // ostali openconnect protokoli i dalje traže kredencijale
    try std.testing.expect(VpnProtocol.gp.needsCredentials());
    try std.testing.expect(!VpnProtocol.gp.usesSaml());
}

test "parse gp_saml client" {
    const src: [:0]const u8 =
        \\.{
        \\    .name = "contoso",
        \\    .vpn = .{ .protocol = .gp_saml, .server = "gp.contoso.com", .username = "nikola@contoso.com" },
        \\    .socks_port = 1082,
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c = try std.zon.parse.fromSliceAlloc(Client, arena.allocator(), src, null, .{});
    try std.testing.expectEqual(VpnProtocol.gp_saml, c.vpn.protocol);
    try std.testing.expect(!c.vpn.protocol.needsCredentials());
}

test "port collision detected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const clients = [_]Client{
        .{ .name = "a", .vpn = .{ .protocol = .fortinet }, .socks_port = 1081 },
        .{ .name = "b", .vpn = .{ .protocol = .fortinet }, .socks_port = 1081 },
    };
    try std.testing.expectError(LoadError.PortCollision, validate(arena.allocator(), &clients));
}
