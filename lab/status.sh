#!/bin/sh
# Is the lab contained right now? Read-only report, safe to run any time.
# The full proof from inside the VM is lab-check.sh (create.sh runs it); its last
# result is shown at the end.
cd "$(dirname "$0")"
ok()  { echo "✅ $1"; }
bad() { echo "❌ $1"; }
state() { incus list "$1" -c s -f csv 2>/dev/null; }

echo "== labnet (the lab's only network)"
if ip -d link show labnet 2>/dev/null | grep -q dummy; then
  ok "labnet exists (dummy, host not on the segment)"
  [ -z "$(ip -o addr show labnet)" ] && ok "no host address on labnet" || bad "labnet has a host address"
else
  echo "   labnet missing: lab and lab-gw can't start (run lab/start.sh)"
fi
[ "$(incus profile device get lab eth0 parent 2>/dev/null)" = labnet ] &&
  [ "$(incus profile device get lab eth0 nictype 2>/dev/null)" = macvlan ] &&
  ok "lab's only NIC: macvlan on labnet" || bad "lab profile is not macvlan on labnet"

echo "== lab-gw (the only way out)"
if [ "$(state lab-gw)" = RUNNING ]; then
  ok "running"
  [ "$(incus exec lab-gw -- sysctl -n net.ipv4.ip_forward)" = 0 ] && ok "IP forwarding off" || bad "IP forwarding ON"
  incus exec lab-gw -- nft list table inet labgw >/dev/null 2>&1 && ok "firewall loaded" || bad "firewall NOT loaded (the lab has no way out)"
  for s in lab-dns squid; do
    incus exec lab-gw -- systemctl is-active -q $s && ok "$s active" || bad "$s not active"
  done
  incus exec lab-gw -- grep -q '^http_access deny private_dst' /etc/squid/squid.conf &&
    ok "Squid denies private destinations" || bad "Squid's private-destination deny missing"
  echo "   allowlist: $(incus exec lab-gw -- grep -c . /etc/squid/lab-allowlist.txt) entries live" \
       "($(grep -Ecv '^[[:space:]]*(#|$)' gateway/allowlist.txt) in gateway/allowlist.txt)"
  echo "   allowed IPs learned: $(incus exec lab-gw -- nft list set inet labgw allowed4 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | wc -l)"
else
  echo "   lab-gw is $(state lab-gw || echo missing): the lab has no network at all"
fi

echo "== lab"
echo "   $(state lab || echo missing)"

echo "== nothing of the lab's on the host"
sudo nft list table inet lab_egress >/dev/null 2>&1 && bad "old host firewall table lab_egress present" || ok "no host firewall table"
[ -f /etc/systemd/system/lab-egress.service ] && bad "old lab-egress.service present" || ok "no boot service"
incus network show labbr >/dev/null 2>&1 && bad "old labbr bridge present" || ok "no old labbr bridge"

echo "== last full check (create.sh)"
if [ -f "$HOME/.cache/lab-check.log" ]; then sed 's/^/   /' "$HOME/.cache/lab-check.log"
else echo "   none yet"; fi
