# vpnsw

Paralelni klijentski VPN-ovi u Docker kontejnerima — jedan OTP ujutru po
klijentu, svi VPN-ovi aktivni istovremeno, "prebacivanje" je trenutno.

Svaki klijentski VPN živi u svom kontejneru (izolacija rešava i preklapajuće
IP opsege), a tebi izlaže na localhost:

- **SOCKS5 proxy** — za browser (preko PAC fajla) i SSH
- **TCP forwarde** — za DB klijente (DBeaver/SSMS), RDP i sve ostalo

Podržani protokoli: `openvpn`, `wireguard`, `fortinet`, `gp` (GlobalProtect),
`anyconnect` — poslednja tri preko open-source [openconnect](https://www.infradead.org/openconnect/)-a,
pa proprietary klijenti (FortiClient, GlobalProtect...) nisu potrebni.

## Zahtevi

- macOS, [Zig](https://ziglang.org) 0.16+, Docker (OrbStack/Docker Desktop)

## Build

```sh
zig build
# binarni je u zig-out/bin/vpnsw — dodaj ga u PATH po želji
```

Docker image se builduje automatski pri prvom `up` (ili ručno: `vpnsw build-image`).

## Konfiguracija

Jedan `.zon` fajl po klijentu u `~/.config/vpnsw/clients/`. Ime fajla mora da
se slaže sa `.name` poljem.

`~/.config/vpnsw/clients/acme.zon`:

```zig
.{
    .name = "acme",
    .vpn = .{
        .protocol = .fortinet,            // openvpn | wireguard | fortinet | gp | anyconnect
        .server = "vpn.acme.com:443",     // za fortinet/gp/anyconnect
        .username = "nikola",
        // .config = "~/vpn/acme.ovpn",   // za openvpn/wireguard
        // .otp_mode = .separate,         // separate (default) | append | none
    },
    .socks_port = 1081,                   // jedinstven po klijentu
    .forwards = .{
        .{ .local = 15433, .remote = "10.0.5.12:1433" },  // npr. SQL Server
    },
    .hosts = .{                           // za pac/ssh-config generatore
        "wms.acme.internal",
        "*.acme.local",
        "10.0.5.0/24",
    },
}
```

`otp_mode`: `.separate` šalje OTP kao drugi odgovor (openconnect token prompt),
`.append` lepi OTP na kraj lozinke (česta Fortinet/OpenVPN varijanta) — ako
konekcija pada uz tačan OTP, probaj drugu varijantu.

## Korišćenje

```sh
vpnsw up acme        # pita lozinku prvi put (čuva u Keychain), pa OTP — i to je sve do sutra
vpnsw up wurth       # drugi klijent paralelno, bez diranja prvog
vpnsw status         # ko je gore, na kojim portovima
vpnsw down acme      # ili: vpnsw down --all
vpnsw logs acme -f   # debug konekcije
vpnsw pass acme      # zameni lozinku u Keychain-u
```

### Browser

```sh
vpnsw pac
```

generiše `~/.config/vpnsw/proxy.pac` koji rutira hostove/opsege iz `hosts`
polja na pravi SOCKS port. U browseru podesi "Automatic proxy configuration
URL" na `file://...putanja...`. **Firefox**: uključi i "Proxy DNS when using
SOCKS v5" — interni hostname-ovi se rezolvuju kroz tunel, u klijentskom DNS-u.
Za Chrome je zgodniji [SwitchyOmega](https://github.com/FelisCatus/SwitchyOmega)
sa istim pravilima.

### SSH

```sh
vpnsw ssh-config     # generiše ~/.config/vpnsw/ssh_config
# pa u ~/.ssh/config dodaj:  Include ~/.config/vpnsw/ssh_config
```

### DB klijenti / RDP

Konektuj se na `127.0.0.1:<forward port>` — npr. DBeaver na `127.0.0.1:15433`
ide pravo na klijentski SQL Server kroz tunel.

## Kako radi

`vpnsw up` pokrene kontejner (`--cap-add NET_ADMIN`, portovi vezani samo na
127.0.0.1), pošalje lozinku+OTP kroz FIFO preko `docker exec` (kredencijali
nikad nisu u env varijablama ni u `docker inspect`), entrypoint podigne VPN,
sačeka da se pojavi tunel interfejs, pa pokrene [gost](https://github.com/go-gost/gost)
kao SOCKS5 + TCP forwarder. Ako VPN sesija padne, kontejner se ugasi i
`vpnsw status` pokaže `PALO` — reconnect je svestan novi `vpnsw up` (novi OTP).

## Ograničenja

- Auto-reconnect ne postoji namerno: nova konekcija traži novi OTP.
- Idle/session timeout na strani klijentskog VPN-a app ne može da zaobiđe.
- OpenVPN konfiguracije koje guraju DNS opcije zahtevaju `script-security` /
  update-resolv-conf podešavanje u .ovpn fajlu ako ti treba DNS kroz taj tunel
  (openconnect protokoli to rade sami).
