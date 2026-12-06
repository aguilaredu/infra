#!/bin/sh
# The lab's networks and profiles, all Incus objects plus one dummy interface.
# No host firewall rules, nothing that runs at boot. Safe to re-run.
#
#   lab ──labnet (macvlan on a dummy, host not on it)── lab-gw ──incusbr0 (NAT)── internet
set -e
cd "$(dirname "$0")/.."

# The gateway's own internet: Incus's default NAT bridge
incus network show incusbr0 >/dev/null 2>&1 || incus network create incusbr0

# labnet: a dummy interface that only parents the lab's and lab-gw's macvlan NICs.
# Not persistent on purpose (lab/start.sh recreates it after a reboot): without it
# Incus refuses to start lab or lab-gw, so a missing labnet fails closed.
if ! ip link show labnet >/dev/null 2>&1; then
  sudo ip link add labnet type dummy
  sudo sysctl -qw net.ipv6.conf.labnet.disable_ipv6=1
  sudo ip link set labnet up
fi

# Profiles: what the lab VM and its gateway are
for p in lab lab-gw; do
  incus profile show $p >/dev/null 2>&1 || incus profile create $p
  incus profile edit $p < files/$p-profile.yaml
done

# Clean up earlier designs, if they were ever installed:
# the labbr bridge and its ACL (lab/create.sh deletes the old VM first) ...
incus network show labbr >/dev/null 2>&1 && incus network delete labbr
incus network acl show lab >/dev/null 2>&1 && incus network acl delete lab
# ... the host-side allowlist firewall and its boot service ...
if [ -f /etc/systemd/system/lab-egress.service ]; then
  sudo systemctl disable --now lab-egress.service
  sudo rm -f /etc/systemd/system/lab-egress.service
  sudo systemctl daemon-reload
fi
sudo rm -rf /etc/lab-egress
sudo nft delete table inet lab_egress 2>/dev/null || true
# ... and the first boot-time fence
if [ -f /etc/systemd/system/labnet.service ]; then
  sudo systemctl disable --now labnet.service
  sudo rm -f /etc/systemd/system/labnet.service /usr/local/sbin/labnet.sh
  sudo nft delete table inet labfence 2>/dev/null || true
fi
true
