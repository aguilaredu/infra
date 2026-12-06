#!/bin/sh
# Runs INSIDE the lab VM as root (create.sh and status.sh do this). Proves the rules:
# allowlisted HTTPS works; everything else, and everything private, doesn't.
# Usage: lab-check.sh <router> <host-lan-ip> <incusbr0-host-ip> <gw-uplink-ip> <labnet-mac> [tailnet-ip]
# create.sh runs a test web server on the host (0.0.0.0:8765) while this runs.
ROUTER=$1 HOST_LAN=$2 HOST_BR=$3 GW_UP=$4 LABNET_MAC=$5 TAILNET=${6:-}
FAIL=0
IF=$(ip route show default | awk '{print $5; exit}')
ok()  { echo "✅ $1"; }
bad() { echo "❌ $1"; FAIL=1; }
reaches() {  # any answer at all, from ping, plain HTTP on 8765 or HTTPS
  ping -c1 -W2 "$1" >/dev/null 2>&1 ||
    curl -s -m3 -o /dev/null "http://$1:8765/" ||
    curl -s -m3 -o /dev/null -k "https://$1/"
}

# --- the internet, through the allowlist ---------------------------------------
curl -fsS -m 10 --retry 2 -o /dev/null https://github.com \
  && ok "allowlisted HTTPS works (github.com)" || bad "github.com unreachable"
GH=$(dig +short github.com | grep -E '^[0-9.]+$' | head -1)

curl -s -m 5 -o /dev/null https://example.com \
  && bad "non-allowlisted HTTPS reachable (example.com)" || ok "non-allowlisted HTTPS blocked"
# Same, but at an allowed IP, so it really reaches the proxy: SNI and Host are checked
curl -s -m 5 -o /dev/null --resolve "example.com:443:$GH" https://example.com \
  && bad "disallowed SNI passed at an allowed IP" || ok "disallowed SNI refused"
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' --resolve "example.com:80:$GH" http://example.com)
case $code in 2*|3*) bad "non-allowlisted plain HTTP reachable ($code)";; *) ok "non-allowlisted plain HTTP blocked ($code)";; esac

dig +time=3 example.com | grep -q 'status: NXDOMAIN' \
  && ok "DNS for a non-allowlisted name: NXDOMAIN" || bad "non-allowlisted name resolves"
dig +time=2 +tries=1 @8.8.8.8 example.com >/dev/null 2>&1 \
  && bad "outside DNS server reachable" || ok "outside DNS blocked"
curl -s -m 5 -o /dev/null -k https://1.1.1.1 \
  && bad "HTTPS to a bare IP works" || ok "HTTPS to a bare IP blocked"
nc -z -w4 "$GH" 22 2>/dev/null \
  && bad "SSH to github.com reachable" || ok "non-HTTP(S) blocked (ssh to github.com)"

# --- nothing private -----------------------------------------------------------
reaches "$ROUTER"   && bad "router $ROUTER reachable"                    || ok "router blocked"
reaches "$HOST_LAN" && bad "host reachable on its LAN address $HOST_LAN"  || ok "host blocked on its LAN address"
reaches "$HOST_BR"  && bad "host reachable on incusbr0 ($HOST_BR)"        || ok "host blocked on incusbr0"
reaches "$GW_UP"    && bad "gateway's incusbr0 address $GW_UP reachable"  || ok "gateway's incusbr0 address blocked"
nc -z -w3 10.77.0.1 3128 2>/dev/null && bad "gateway's proxy port reachable" || ok "gateway's own ports blocked"
if [ -n "$TAILNET" ]; then
  reaches "$TAILNET" && bad "tailnet $TAILNET reachable" || ok "tailnet blocked"
fi

# --- the host is not on labnet -------------------------------------------------
# Send straight to labnet's own MAC (the host side): with a bridge, a host that
# forwards would route this. On macvlan it must go nowhere.
ip neigh replace 10.77.0.254 lladdr "$LABNET_MAC" dev "$IF" nud permanent
for t in "$HOST_LAN" "$ROUTER"; do ip route add "$t/32" via 10.77.0.254 dev "$IF" 2>/dev/null; done
if reaches "$HOST_LAN" || reaches "$ROUTER"; then bad "traffic sent to labnet's MAC reaches the host/LAN"
else ok "traffic sent to labnet's MAC goes nowhere"; fi
for t in "$HOST_LAN" "$ROUTER"; do ip route del "$t/32" 2>/dev/null; done
ip neigh del 10.77.0.254 dev "$IF" 2>/dev/null

# IPv6: give ourselves a link-local address for a moment and ask everyone on labnet
# to answer. Nobody (host or gateway) may.
sysctl -qw "net.ipv6.conf.$IF.disable_ipv6=0"
ip -6 addr add fe80::77:50/64 dev "$IF" nodad 2>/dev/null
others=$(ping -6 -c2 -W2 "ff02::1%$IF" 2>/dev/null | awk '/bytes from/ {print $4}' | grep -v '^fe80::77:50' | sort -u)
ip -6 addr del fe80::77:50/64 dev "$IF" 2>/dev/null
[ -n "$others" ] && bad "IPv6 link-local answers on labnet: $others" || ok "no IPv6 neighbours on labnet"

exit $FAIL
