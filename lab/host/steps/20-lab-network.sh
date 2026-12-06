#!/bin/sh
# The lab's network, rules and profile, stored in Incus's own configuration.
# Incus enforces them whenever the network exists. Nothing runs at boot. Safe to re-run.
set -e
cd "$(dirname "$0")/.."

# Rules: internet yes, anything private no, SSH in only from this machine
incus network acl show lab >/dev/null 2>&1 || incus network acl create lab
incus network acl edit lab < files/lab-acl.yaml

# Network: its own bridge, NAT to the internet, no IPv6, rules attached
incus network show labbr >/dev/null 2>&1 ||
  incus network create labbr ipv4.address=10.77.0.1/24 ipv4.nat=true ipv6.address=none
incus network set labbr security.acls=lab
incus network set labbr security.acls.default.egress.action=reject
incus network set labbr security.acls.default.ingress.action=reject

# Profile: what a lab VM is. Its only NIC is on labbr, with anti-spoofing on.
incus profile show lab >/dev/null 2>&1 || incus profile create lab
incus profile edit lab < files/lab-profile.yaml

# Clean up the old boot-time approach, if it was ever installed
if [ -f /etc/systemd/system/labnet.service ]; then
  sudo systemctl disable --now labnet.service
  sudo rm -f /etc/systemd/system/labnet.service /usr/local/sbin/labnet.sh
  sudo nft delete table inet labfence 2>/dev/null || true
fi
