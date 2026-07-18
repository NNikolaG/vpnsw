#!/bin/sh
# vpnsw entrypoint: podigne VPN po VPN_TYPE, pa gost (SOCKS5 + TCP forwardi).
# Kredencijali stižu kroz FIFO /run/creds (vpnsw ih šalje preko `docker exec`),
# tako da nikad ne završe u env varijablama ni u `docker inspect` izlazu.
set -u

VPN_TYPE="${VPN_TYPE:?VPN_TYPE je obavezan}"
VPN_SERVER="${VPN_SERVER:-}"
VPN_USERNAME="${VPN_USERNAME:-}"
OTP_MODE="${OTP_MODE:-separate}"
FORWARDS="${FORWARDS:-}"
SOCKS_PORT=1080

log() { echo "[vpnsw] $*"; }

PASS=""
OTP=""
COOKIE=""
case "$VPN_TYPE" in
    wireguard)
        : # wireguard nema interaktivni auth
        ;;
    gp_saml)
        # SAML auth je već odrađen na hostu — stiže samo cookie (jedan red)
        mkfifo /run/creds
        log "čekam SAML cookie na /run/creds ..."
        IFS= read -r COOKIE < /run/creds
        rm -f /run/creds
        log "cookie primljen"
        ;;
    *)
        mkfifo /run/creds
        log "čekam kredencijale na /run/creds ..."
        # jedan open, dva reada — pošiljalac šalje "lozinka\notp\n" u jednom streamu
        { IFS= read -r PASS; IFS= read -r OTP; } < /run/creds
        rm -f /run/creds
        log "kredencijali primljeni"
        ;;
esac

# snapshot interfejsa PRE podizanja VPN-a — kernel u kontejneru već ima
# default uređaje (tunl0, sit0...) koji bi lažno prošli kao "tunel je gore"
IFACES_BEFORE=" $(ls /sys/class/net | tr '\n' ' ') "
new_iface() {
    for ifc in $(ls /sys/class/net); do
        case "$IFACES_BEFORE" in
            *" $ifc "*) continue ;;
        esac
        echo "$ifc"
        return 0
    done
    return 1
}

VPN_PID=""
case "$VPN_TYPE" in
    openvpn)
        AUTH=/run/auth.txt
        umask 077
        if [ "$OTP_MODE" = "append" ]; then
            printf '%s\n%s\n' "$VPN_USERNAME" "$PASS$OTP" > "$AUTH"
        else
            printf '%s\n%s\n' "$VPN_USERNAME" "$PASS" > "$AUTH"
        fi
        openvpn --config /vpn/client.conf --auth-user-pass "$AUTH" --auth-nocache &
        VPN_PID=$!
        ;;
    wireguard)
        wg-quick up /vpn/client.conf || exit 1
        ;;
    fortinet|gp|anyconnect)
        if [ "$OTP_MODE" = "append" ]; then
            CREDS="$PASS$OTP"
        else
            CREDS=$(printf '%s\n%s' "$PASS" "$OTP")
        fi
        printf '%s\n' "$CREDS" | openconnect \
            --protocol="$VPN_TYPE" \
            --user="$VPN_USERNAME" \
            --passwd-on-stdin \
            --non-inter \
            "$VPN_SERVER" &
        VPN_PID=$!
        ;;
    gp_saml)
        # SAML cookie dobijen na hostu — openconnect samo diže tunel sa njim.
        VPN_HOST="${VPN_HOST:?VPN_HOST je obavezan za gp_saml}"
        set -- --protocol=gp --cookie-on-stdin --non-inter
        [ -n "${VPN_FINGERPRINT:-}" ] && set -- "$@" --servercert "$VPN_FINGERPRINT"
        printf '%s\n' "$COOKIE" | openconnect "$@" "$VPN_HOST" &
        VPN_PID=$!
        ;;
    *)
        log "nepoznat VPN_TYPE: $VPN_TYPE"
        exit 1
        ;;
esac

# sačekaj da se pojavi NOVI interfejs (tunel)
log "čekam tunel interfejs ..."
i=0
until TUN_IF=$(new_iface); do
    i=$((i + 1))
    if [ "$i" -gt 60 ]; then
        log "tunel se nije pojavio za 60s — odustajem"
        exit 1
    fi
    if [ -n "$VPN_PID" ] && ! kill -0 "$VPN_PID" 2>/dev/null; then
        log "VPN proces je umro tokom konekcije (pogrešna lozinka/OTP?)"
        exit 1
    fi
    sleep 1
done
log "tunel je gore: $TUN_IF"

# gost: SOCKS5 + statički TCP forwardi ("local=host:port", razdvojeni razmacima)
set -- -L "socks5://:${SOCKS_PORT}"
for fwd in $FORWARDS; do
    local_port="${fwd%%=*}"
    remote="${fwd#*=}"
    set -- "$@" -L "tcp://:${local_port}/${remote}"
done
log "pokrećem gost: $*"
gost "$@" &
GOST_PID=$!

# nadzor: ako VPN ili gost padnu, kontejner staje (status vidljiv u `vpnsw status`)
while true; do
    if [ -n "$VPN_PID" ] && ! kill -0 "$VPN_PID" 2>/dev/null; then
        log "VPN proces je pao — gasim kontejner"
        exit 1
    fi
    if [ ! -e "/sys/class/net/$TUN_IF" ]; then
        log "tunel interfejs $TUN_IF je nestao — gasim kontejner"
        exit 1
    fi
    if ! kill -0 "$GOST_PID" 2>/dev/null; then
        log "gost je pao — gasim kontejner"
        exit 1
    fi
    sleep 5
done
