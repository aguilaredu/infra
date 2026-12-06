#!/bin/sh
# Egress allowlist: the lab VM can reach only the domains in files/egress-allowlist.txt
# (and their subdomains). Safe to re-run; re-run after editing the allowlist.
#
#  1. Incus' dnsmasq (the VM's only DNS server) gets one nftset= line per domain.
#     When it resolves an allowlisted name, it adds the IPs to inet lab_egress allow4/allow6.
#  2. files/lab-egress.nft lets traffic from labbr reach only those IPs
#     (tcp 22/80/443, udp 123/443) and the host only for DNS/DHCP.
#  3. files/lab-egress.service loads the table at boot, before Incus starts the VM.
#
# Emergency off switch: sudo nft delete table inet lab_egress   (until next reboot)
set -e
cd "$(dirname "$0")/.."
NET=labbr
ALLOWLIST=files/egress-allowlist.txt
NFT_FILE=/etc/lab-egress/lab-egress.nft
UNIT=/etc/systemd/system/lab-egress.service

# dnsmasq must support nftset (Ubuntu 24.04's does)
dnsmasq --version | tr ' ' '\n' | grep -qx nftset || {
  echo "This machine's dnsmasq has no nftset support (needs dnsmasq 2.87+ built with it)."
  exit 1; }

# 1. Firewall table. Reloading it empties the sets, so only reload when it changed
#    or isn't loaded, and then make dnsmasq forget its cache so the sets refill.
sudo nft -c -f files/lab-egress.nft
reloaded=no
if ! sudo cmp -s files/lab-egress.nft "$NFT_FILE" || ! sudo nft list table inet lab_egress >/dev/null 2>&1; then
  sudo install -D -m 0644 files/lab-egress.nft "$NFT_FILE"
  sudo nft -f "$NFT_FILE"
  reloaded=yes
fi

# 2. Load it at every boot
if ! sudo cmp -s files/lab-egress.service "$UNIT"; then
  sudo install -m 0644 files/lab-egress.service "$UNIT"
  sudo systemctl daemon-reload
fi
sudo systemctl enable lab-egress.service >/dev/null 2>&1
sudo systemctl start lab-egress.service

# 3. dnsmasq: one nftset= line per allowlisted domain
domains=$(sed 's/#.*//; s/[[:space:]]//g; /^$/d; s/^\*\.//; s/\.$//' "$ALLOWLIST" | tr 'A-Z' 'a-z' | sort -u)
[ -n "$domains" ] || { echo "$ALLOWLIST is empty; refusing to cut the lab off completely."; exit 1; }
bad=$(echo "$domains" | grep -Ev '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$' || true)
[ -z "$bad" ] || { echo "Not valid domains in $ALLOWLIST: $bad"; exit 1; }
lines=$(for d in $domains; do
  echo "nftset=/$d/4#inet#lab_egress#allow4,6#inet#lab_egress#allow6"
done)
if [ "$(incus network get $NET raw.dnsmasq)" != "$lines" ]; then
  incus network set $NET raw.dnsmasq="$lines"   # Incus restarts dnsmasq: empty cache
  reloaded=yes
elif [ $reloaded = yes ]; then
  sudo pkill -HUP -f "dnsmasq.*networks/$NET/" || true   # SIGHUP clears dnsmasq's cache
fi

# A running VM's own resolver cache holds IPs that never went into the sets
if [ $reloaded = yes ] && [ "$(incus list lab -c s -f csv 2>/dev/null)" = RUNNING ]; then
  incus exec lab -- resolvectl flush-caches 2>/dev/null || echo "Inside the VM run: sudo resolvectl flush-caches"
fi

echo "egress allowlist: $(echo "$domains" | wc -l) domains"
