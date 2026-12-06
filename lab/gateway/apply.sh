#!/bin/sh
# Push the gateway's config and the allowlist into lab-gw, then reload it.
# Run on the laptop after editing gateway/ (create.sh runs it too). No rebuild.
# Everything it changes lives inside the lab-gw container, never on the host.
set -e
cd "$(dirname "$0")"
GW=lab-gw
die() { echo "❌ $1"; exit 1; }

[ "$(incus list $GW -c s -f csv 2>/dev/null)" = RUNNING ] || die "$GW is not running (lab/start.sh)"

# allowlist.txt -> Squid's domain list and dnsmasq's per-domain lines
entries=$(grep -Ev '^[[:space:]]*(#|$)' allowlist.txt | tr -d ' \t\r' | tr 'A-Z' 'a-z' | sort -u)
[ -n "$entries" ] || die "allowlist.txt is empty; refusing to cut the lab off completely"
bad=$(echo "$entries" | grep -Ev '^\.?([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$' || true)
[ -z "$bad" ] || die "not valid entries in allowlist.txt: $bad"

# Upstream DNS for allowlisted names: Incus's DNS on incusbr0 (the gateway's own network)
UP=$(incus network get incusbr0 ipv4.address | cut -d/ -f1)
[ -n "$UP" ] || die "can't read incusbr0's address"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
echo "$entries" > "$TMP/lab-allowlist.txt"
# dnsmasq always matches subdomains too; that's fine, Squid enforces the exact form.
for e in $entries; do
  d=${e#.}
  echo "server=/$d/$UP"                          # resolve it upstream
  echo "nftset=/$d/4#inet#labgw#allowed4"        # and let the lab connect to its IPs
done | sort -u > "$TMP/allowlist.conf"

push() { incus file push "$1" "$GW$2" --create-dirs --uid 0 --gid 0 --mode "${3:-0644}" >/dev/null; }
push nftables.conf           /etc/nftables.conf 0755
push sysctl.conf             /etc/sysctl.d/90-lab-gw.conf
push squid.conf              /etc/squid/squid.conf
push "$TMP/lab-allowlist.txt" /etc/squid/lab-allowlist.txt
push dnsmasq.conf            /etc/lab-dns/dnsmasq.conf
push "$TMP/allowlist.conf"   /etc/lab-dns/allowlist.conf
push lab-dns.service         /etc/systemd/system/lab-dns.service

incus exec $GW -- sh -s <<'EOF'
set -e
sysctl -q --system >/dev/null
# Squid needs a certificate for its HTTPS port even though it never decrypts.
if [ ! -f /etc/squid/lab-gw.pem ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=lab-gw \
    -keyout /etc/squid/lab-gw.pem -out /etc/squid/lab-gw.pem 2>/dev/null
  chgrp proxy /etc/squid/lab-gw.pem; chmod 0640 /etc/squid/lab-gw.pem
fi
nft -c -f /etc/nftables.conf
squid -k parse -f /etc/squid/squid.conf 2>&1 | grep -E 'ERROR|FATAL' && exit 1
systemctl daemon-reload
systemctl enable -q nftables lab-dns squid
# Reloading the firewall empties the allowed-IP set; restarting DNS empties its cache
# so the set refills on the next lookups.
systemctl restart nftables
systemctl restart lab-dns
systemctl restart squid
[ "$(sysctl -n net.ipv4.ip_forward)" = 0 ] || { echo "ip_forward is not 0"; exit 1; }
EOF

# The lab's own resolver cache may hold IPs the fresh set doesn't have yet.
[ "$(incus list lab -c s -f csv 2>/dev/null)" = RUNNING ] &&
  incus exec lab -- resolvectl flush-caches 2>/dev/null || true

echo "✅ lab-gw: $(echo "$entries" | wc -l) allowlist entries applied"
