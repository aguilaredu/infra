#!/bin/sh
# Start the lab (after a reboot, or any time): labnet, then the gateway, then the VM.
# Nothing for the lab starts at boot; this is how it comes up. Safe to re-run.
set -e
cd "$(dirname "$0")"
die() { echo "❌ $1"; exit 1; }
running() { [ "$(incus list "$1" -c s -f csv 2>/dev/null)" = RUNNING ]; }

# labnet: the dummy interface that parents the lab's and the gateway's macvlan NICs
# (same as host/steps/20-lab-network.sh). Without it neither can start: fail closed.
if ! ip link show labnet >/dev/null 2>&1; then
  sudo ip link add labnet type dummy
  sudo sysctl -qw net.ipv6.conf.labnet.disable_ipv6=1
  sudo ip link set labnet up
fi

running lab-gw || incus start lab-gw
n=0
until incus exec lab-gw -- systemctl is-active -q nftables lab-dns squid 2>/dev/null; do
  n=$((n + 1)); [ $n -gt 30 ] && die "lab-gw's services didn't come up. Look: incus exec lab-gw -- systemctl --failed"
  sleep 2
done
[ "$(incus exec lab-gw -- sysctl -n net.ipv4.ip_forward)" = 0 ] || die "lab-gw forwards IP; not starting the lab"

running lab || incus start lab
echo "✅ lab is up (ssh lab)"
