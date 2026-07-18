# vpnsw

Paralelni klijentski VPN-ovi u Docker kontejnerima — jedan OTP ujutru po
klijentu, svi VPN-ovi aktivni istovremeno, "prebacivanje" je trenutno.

Svaki klijentski VPN živi u svom kontejneru (izolacija rešava i preklapajuće
IP opsege), a tebi izlaže na localhost:

- **SOCKS5 proxy** — za browser (preko PAC fajla) i SSH
- **TCP forwarde** — za DB klijente (DBeaver/SSMS), RDP i sve ostalo

Podržani protokoli: `openvpn`, `wireguard`, `fortinet`, `gp` (GlobalProtect sa
lozinkom+OTP), `gp_saml` (GlobalProtect sa Azure AD / Microsoft SAML SSO),
`anyconnect` — openconnect protokoli rade preko open-source
[openconnect](https://www.infradead.org/openconnect/)-a, pa proprietary klijenti
(FortiClient, GlobalProtect...) nisu potrebni.

## Instalacija

```sh
sudo curl -fsSL https://github.com/nnikolagutic/vpnsw/releases/latest/download/vpnsw \
     -o /usr/local/bin/vpnsw && sudo chmod +x /usr/local/bin/vpnsw
```

Binarni je universal (Apple Silicon + Intel) i samodovoljan — pored njega treba
samo Docker (OrbStack/Docker Desktop); Docker image se builduje sam pri prvom
`vpnsw up`. Za `gp_saml` klijente još i `openconnect` na hostu
(`brew install openconnect`) — SAML login traži browser, pa se radi na macOS-u,
ne u kontejneru.

## Build iz koda

- macOS, [Zig](https://ziglang.org) 0.16+, Docker (OrbStack/Docker Desktop)

```sh
zig build
# binarni je u zig-out/bin/vpnsw — dodaj ga u PATH po želji

zig build release
# release binarni (arm64 + x86_64 + universal) u zig-out/release/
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
        .protocol = .fortinet,            // openvpn | wireguard | fortinet | gp | gp_saml | anyconnect
        .server = "vpn.acme.com:443",     // za fortinet/gp/gp_saml/anyconnect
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
konekcija pada uz tačan OTP, probaj drugu varijantu. (Ne odnosi se na `gp_saml` —
on nema lozinku ni OTP, vidi ispod.)

### GlobalProtect sa Microsoft / Azure AD (`gp_saml`)

Kad GlobalProtect koristi Microsoft SSO (browser login + number-matching u
Microsoft Authenticator-u), nema lozinke ni OTP koda koji bi se ukucao —
auth ide kroz browser. `vpnsw` to rešava ovako:

1. `vpnsw up <klijent>` na hostu pokrene `openconnect --authenticate` koji ti
   otvori Microsoft login u browseru; potvrdiš prikazani broj u Authenticator-u.
2. openconnect **ne diže tunel** — samo vrati auth *cookie* (+ gateway host i
   cert fingerprint).
3. `vpnsw` cookie ubaci u kontejner kroz isti FIFO kanal (nikad u env/`docker
   inspect`), a kontejner sa njim digne tunel (`openconnect --cookie-on-stdin`).

`.zon` za ovakvog klijenta nema `otp_mode`, samo `protocol`, `server` i
`username` (email za Azure AD):

```zig
.{
    .name = "contoso",
    .vpn = .{
        .protocol = .gp_saml,
        .server = "gp.contoso.com",
        .username = "nikola@contoso.com",
    },
    .socks_port = 1082,
}
```

Cookie je kratkog veka — kao i OTP, jedan login ujutru po klijentu.

## Korišćenje

```sh
vpnsw up acme        # pita lozinku prvi put (čuva u Keychain), pa OTP — i to je sve do sutra
vpnsw up wurth       # drugi klijent paralelno, bez diranja prvog
vpnsw status         # ko je gore, na kojim portovima
vpnsw down acme      # ili: vpnsw down --all
vpnsw logs acme -f   # debug konekcije
vpnsw pass acme      # zameni lozinku u Keychain-u
vpnsw help           # pregled komandi + prvi koraci (za nove korisnike)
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
