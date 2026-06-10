const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const config = @import("config.zig");
const docker = @import("docker.zig");
const generate = @import("generate.zig");
const keychain = @import("keychain.zig");
const term = @import("term.zig");

const image_tag = "vpnsw:latest";
const embedded_dockerfile = @embedFile("docker/Dockerfile");
const embedded_entrypoint = @embedFile("docker/entrypoint.sh");

const usage =
    \\vpnsw — paralelni klijentski VPN-ovi u kontejnerima
    \\
    \\Komande:
    \\  up <klijent>         podigni VPN za klijenta (pita za lozinku/OTP)
    \\  down <klijent>       spusti VPN za klijenta
    \\  down --all           spusti sve
    \\  status               stanje svih klijenata
    \\  logs <klijent> [-f]  logovi konekcije
    \\  list                 klijenti iz ~/.config/vpnsw/clients/
    \\  pass <klijent>       upiši/zameni lozinku u macOS Keychain
    \\  pac                  generiši ~/.config/vpnsw/proxy.pac za browser
    \\  ssh-config           generiši ~/.config/vpnsw/ssh_config
    \\  build-image          (re)builduj docker image vpnsw:latest
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const ctx: Ctx = .{
        .arena = arena,
        .gpa = init.gpa,
        .io = init.io,
        .home = init.environ_map.get("HOME") orelse fail("HOME nije postavljen", .{}),
    };

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        term.print(ctx.io, "{s}", .{usage});
        std.process.exit(1);
    }
    const cmd = args[1];
    const rest = args[2..];

    if (std.mem.eql(u8, cmd, "list")) return cmdList(ctx);
    if (std.mem.eql(u8, cmd, "status")) return cmdStatus(ctx);
    if (std.mem.eql(u8, cmd, "up")) return cmdUp(ctx, requireName(rest));
    if (std.mem.eql(u8, cmd, "down")) return cmdDown(ctx, requireName(rest));
    if (std.mem.eql(u8, cmd, "logs")) return cmdLogs(ctx, rest);
    if (std.mem.eql(u8, cmd, "pass")) return cmdPass(ctx, requireName(rest));
    if (std.mem.eql(u8, cmd, "pac")) return cmdPac(ctx);
    if (std.mem.eql(u8, cmd, "ssh-config")) return cmdSshConfig(ctx);
    if (std.mem.eql(u8, cmd, "build-image")) return cmdBuildImage(ctx);

    fail("nepoznata komanda: {s}\n\n{s}", .{ cmd, usage });
}

fn requireName(rest: []const [:0]const u8) []const u8 {
    if (rest.len < 1) fail("nedostaje ime klijenta\n\n{s}", .{usage});
    return rest[0];
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn sleepMs(ctx: Ctx, ms: i64) void {
    ctx.io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

// ---------------------------------------------------------------- list/status

fn cmdList(ctx: Ctx) !void {
    const clients = try loadClients(ctx);
    if (clients.len == 0) {
        const dir = try config.configDir(ctx);
        term.print(ctx.io, "nema klijenata — dodaj <ime>.zon u {s}\n", .{dir});
        return;
    }
    for (clients) |c| {
        term.print(ctx.io, "{s:<20} {s:<10} socks:{d}  forwardi:{d}\n", .{
            c.name, @tagName(c.vpn.protocol), c.socks_port, c.forwards.len,
        });
    }
}

fn cmdStatus(ctx: Ctx) !void {
    const clients = try loadClients(ctx);
    term.print(ctx.io, "{s:<20} {s:<10} {s:<8} {s}\n", .{ "KLIJENT", "PROTOKOL", "STANJE", "PORTOVI" });
    for (clients) |c| {
        const cname = try docker.containerName(ctx, c.name);
        const state = try docker.containerState(ctx, cname);
        const state_str = switch (state) {
            .running => "UP",
            .exited => "PALO",
            .missing => "-",
        };
        var ports: std.ArrayList(u8) = .empty;
        try ports.print(ctx.arena, "socks:{d}", .{c.socks_port});
        for (c.forwards) |f| try ports.print(ctx.arena, " {d}->{s}", .{ f.local, f.remote });
        term.print(ctx.io, "{s:<20} {s:<10} {s:<8} {s}\n", .{
            c.name, @tagName(c.vpn.protocol), state_str, ports.items,
        });
    }
}

fn loadClients(ctx: Ctx) ![]config.Client {
    return config.loadAll(ctx) catch |err| switch (err) {
        config.LoadError.ConfigDirMissing => {
            const dir = try config.configDir(ctx);
            std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch {};
            return &.{};
        },
        config.LoadError.ParseFailed,
        config.LoadError.PortCollision,
        config.LoadError.NameMismatch,
        => std.process.exit(1),
        else => return err,
    };
}

// ------------------------------------------------------------------------- up

fn cmdUp(ctx: Ctx, name: []const u8) !void {
    const client = config.loadOne(ctx, name) catch |err| switch (err) {
        error.FileNotFound => fail("klijent \"{s}\" ne postoji — vidi `vpnsw list`", .{name}),
        else => return err,
    };

    if (!try docker.imageExists(ctx, image_tag)) {
        term.print(ctx.io, "image {s} ne postoji — buildujem...\n", .{image_tag});
        try cmdBuildImage(ctx);
    }

    const cname = try docker.containerName(ctx, name);
    _ = try docker.run(ctx, &.{ "docker", "rm", "-f", cname });

    // kredencijali se prikupljaju PRE pokretanja kontejnera
    var pass: []const u8 = "";
    var otp: []const u8 = "";
    if (client.vpn.protocol.needsCredentials()) {
        pass = (try keychain.get(ctx, name)) orelse blk: {
            const p = try term.promptHidden(ctx.io, ctx.arena, "Lozinka (čuva se u Keychain): ");
            try keychain.set(ctx, name, p);
            break :blk p;
        };
        if (client.vpn.otp_mode != .none) {
            otp = try term.prompt(ctx.io, ctx.arena, "OTP kod: ");
        }
    }

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{
        "docker",       "run",
        "-d",           "--name",
        cname,          "--cap-add",
        "NET_ADMIN",    "--device",
        "/dev/net/tun", "--restart",
        "no",           "-p",
        try std.fmt.allocPrint(ctx.arena, "127.0.0.1:{d}:1080", .{client.socks_port}),
    });
    for (client.forwards) |f| {
        try argv.appendSlice(ctx.arena, &.{
            "-p", try std.fmt.allocPrint(ctx.arena, "127.0.0.1:{d}:{d}", .{ f.local, f.local }),
        });
    }
    try argv.appendSlice(ctx.arena, &.{
        "-e", try std.fmt.allocPrint(ctx.arena, "VPN_TYPE={s}", .{@tagName(client.vpn.protocol)}),
        "-e", try std.fmt.allocPrint(ctx.arena, "VPN_SERVER={s}", .{client.vpn.server}),
        "-e", try std.fmt.allocPrint(ctx.arena, "VPN_USERNAME={s}", .{client.vpn.username}),
        "-e", try std.fmt.allocPrint(ctx.arena, "OTP_MODE={s}", .{@tagName(client.vpn.otp_mode)}),
    });
    if (client.forwards.len > 0) {
        var fwd: std.ArrayList(u8) = .empty;
        for (client.forwards, 0..) |f, i| {
            if (i > 0) try fwd.append(ctx.arena, ' ');
            try fwd.print(ctx.arena, "{d}={s}", .{ f.local, f.remote });
        }
        try argv.appendSlice(ctx.arena, &.{
            "-e", try std.fmt.allocPrint(ctx.arena, "FORWARDS={s}", .{fwd.items}),
        });
    }
    if (client.vpn.protocol.needsConfigFile()) {
        const abs = try resolveConfigPath(ctx, client.vpn.config);
        try argv.appendSlice(ctx.arena, &.{
            "-v", try std.fmt.allocPrint(ctx.arena, "{s}:/vpn/client.conf:ro", .{abs}),
        });
    }
    try argv.append(ctx.arena, image_tag);

    const run_res = try docker.run(ctx, argv.items);
    if (!run_res.ok) fail("docker run nije uspeo:\n{s}", .{run_res.stderr});

    if (client.vpn.protocol.needsCredentials()) {
        try sendCredentials(ctx, cname, pass, otp);
    }

    term.print(ctx.io, "povezujem se", .{});
    try waitHealthy(ctx, cname);

    term.print(ctx.io, "\n{s} je UP\n  SOCKS5:  127.0.0.1:{d}\n", .{ name, client.socks_port });
    for (client.forwards) |f| {
        term.print(ctx.io, "  forward: 127.0.0.1:{d} -> {s}\n", .{ f.local, f.remote });
    }
}

/// Ekspanduje ~ i pretvara u apsolutnu putanju (docker -v zahteva apsolutnu).
fn resolveConfigPath(ctx: Ctx, raw: []const u8) ![]const u8 {
    if (raw.len == 0) fail("vpn.config fajl nije naveden u konfiguraciji", .{});
    var path = raw;
    if (std.mem.startsWith(u8, path, "~/")) {
        path = try std.fs.path.join(ctx.arena, &.{ ctx.home, path[2..] });
    }
    if (!std.fs.path.isAbsolute(path)) {
        const cwd_path = try std.process.currentPathAlloc(ctx.io, ctx.arena);
        path = try std.fs.path.join(ctx.arena, &.{ cwd_path, path });
    }
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch
        fail("vpn.config fajl ne postoji: {s}", .{path});
    return path;
}

/// Entrypoint u kontejneru čeka kredencijale na FIFO /run/creds —
/// sačekaj da se FIFO pojavi pa upiši "lozinka\notp\n" kroz docker exec.
fn sendCredentials(ctx: Ctx, cname: []const u8, pass: []const u8, otp: []const u8) !void {
    var tries: u32 = 0;
    const ready = while (tries < 30) : (tries += 1) {
        const probe = try docker.run(ctx, &.{ "docker", "exec", cname, "test", "-p", "/run/creds" });
        if (probe.ok) break true;
        if (try docker.containerState(ctx, cname) != .running) {
            try dumpLogsAndFail(ctx, cname);
        }
        sleepMs(ctx, 500);
    } else false;
    if (!ready) fail("kontejner nije zatražio kredencijale — vidi `vpnsw logs {s}`", .{cname["vpnsw-".len..]});

    const input = try std.fmt.allocPrint(ctx.arena, "{s}\n{s}\n", .{ pass, otp });
    const ok = try docker.runWithStdin(
        ctx,
        &.{ "docker", "exec", "-i", cname, "sh", "-c", "cat > /run/creds" },
        input,
    );
    if (!ok) fail("slanje kredencijala nije uspelo — vidi `vpnsw logs`", .{});
}

/// Konekcija je zdrava kad gost proradi (entrypoint ga diže tek pošto tunel proradi).
fn waitHealthy(ctx: Ctx, cname: []const u8) !void {
    var tries: u32 = 0;
    while (tries < 90) : (tries += 1) {
        if (try docker.containerState(ctx, cname) != .running) {
            try dumpLogsAndFail(ctx, cname);
        }
        const gost = try docker.run(ctx, &.{ "docker", "exec", cname, "pgrep", "gost" });
        if (gost.ok) return;
        term.print(ctx.io, ".", .{});
        sleepMs(ctx, 1000);
    }
    fail("\nkonekcija se nije podigla za 90s — vidi `vpnsw logs`", .{});
}

fn dumpLogsAndFail(ctx: Ctx, cname: []const u8) !noreturn {
    const logs = try docker.run(ctx, &.{ "docker", "logs", "--tail", "30", cname });
    fail("\nkonekcija nije uspela. Poslednji logovi:\n{s}{s}", .{ logs.stdout, logs.stderr });
}

// ------------------------------------------------------------- down/logs/pass

fn cmdDown(ctx: Ctx, name: []const u8) !void {
    if (std.mem.eql(u8, name, "--all")) {
        const clients = try loadClients(ctx);
        for (clients) |c| try downOne(ctx, c.name);
        return;
    }
    try downOne(ctx, name);
}

fn downOne(ctx: Ctx, name: []const u8) !void {
    const cname = try docker.containerName(ctx, name);
    if (try docker.containerState(ctx, cname) == .missing) {
        term.print(ctx.io, "{s}: već je dole\n", .{name});
        return;
    }
    const res = try docker.run(ctx, &.{ "docker", "rm", "-f", cname });
    if (res.ok) {
        term.print(ctx.io, "{s}: spušteno\n", .{name});
    } else {
        term.eprint("{s}: docker rm nije uspeo:\n{s}", .{ name, res.stderr });
    }
}

fn cmdLogs(ctx: Ctx, rest: []const [:0]const u8) !void {
    const name = requireName(rest);
    const cname = try docker.containerName(ctx, name);
    const follow = rest.len > 1 and std.mem.eql(u8, rest[1], "-f");
    const argv: []const []const u8 = if (follow)
        &.{ "docker", "logs", "-f", cname }
    else
        &.{ "docker", "logs", cname };
    const code = try docker.runInherit(ctx, argv);
    std.process.exit(code);
}

fn cmdPass(ctx: Ctx, name: []const u8) !void {
    _ = config.loadOne(ctx, name) catch |err| switch (err) {
        error.FileNotFound => fail("klijent \"{s}\" ne postoji — vidi `vpnsw list`", .{name}),
        else => return err,
    };
    const pass = try term.promptHidden(ctx.io, ctx.arena, "Nova lozinka: ");
    try keychain.set(ctx, name, pass);
    term.print(ctx.io, "sačuvano u Keychain (servis \"vpnsw\", nalog \"{s}\")\n", .{name});
}

// ------------------------------------------------------------------ generatori

fn cmdPac(ctx: Ctx) !void {
    const clients = try loadClients(ctx);
    const content = try generate.pac(ctx.arena, clients);
    const path = try writeConfigFile(ctx, "proxy.pac", content);
    term.print(ctx.io,
        \\{s}
        \\PAC fajl: {s}
        \\Podesi browser na "Automatic proxy configuration URL":
        \\  file://{s}
        \\(Firefox: uključi i "Proxy DNS when using SOCKS v5")
        \\
    , .{ content, path, path });
}

fn cmdSshConfig(ctx: Ctx) !void {
    const clients = try loadClients(ctx);
    const content = try generate.sshConfig(ctx.arena, clients);
    const path = try writeConfigFile(ctx, "ssh_config", content);
    term.print(ctx.io,
        \\{s}
        \\Snimljeno u: {s}
        \\Dodaj na vrh ~/.ssh/config:
        \\  Include {s}
        \\
    , .{ content, path, path });
}

fn writeConfigFile(ctx: Ctx, name: []const u8, content: []const u8) ![]const u8 {
    const dir_path = try std.fs.path.join(ctx.arena, &.{ ctx.home, ".config", "vpnsw" });
    var dir = try std.Io.Dir.cwd().createDirPathOpen(ctx.io, dir_path, .{});
    defer dir.close(ctx.io);
    try dir.writeFile(ctx.io, .{ .sub_path = name, .data = content });
    return std.fs.path.join(ctx.arena, &.{ dir_path, name });
}

// ------------------------------------------------------------------ image build

fn cmdBuildImage(ctx: Ctx) !void {
    const build_dir_path = try std.fs.path.join(ctx.arena, &.{ ctx.home, ".cache", "vpnsw", "image" });
    var build_dir = try std.Io.Dir.cwd().createDirPathOpen(ctx.io, build_dir_path, .{});
    defer build_dir.close(ctx.io);
    try build_dir.writeFile(ctx.io, .{ .sub_path = "Dockerfile", .data = embedded_dockerfile });
    try build_dir.writeFile(ctx.io, .{ .sub_path = "entrypoint.sh", .data = embedded_entrypoint });

    const code = try docker.runInherit(ctx, &.{
        "docker", "build", "-t", image_tag, build_dir_path,
    });
    if (code != 0) fail("docker build nije uspeo", .{});
    term.print(ctx.io, "image {s} spreman\n", .{image_tag});
}

test {
    _ = config;
    _ = generate;
}
