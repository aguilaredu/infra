#!/bin/sh
# Is this machine ready to host the lab? Changes nothing.
# A ❌ line says what to do; setup.sh already does everything a script can.
ok()  { echo "✅ $1"; }
bad() { echo "❌ $1 → $2"; FAIL=1; }
FAIL=0

[ -e /dev/kvm ] && ok "KVM available" \
  || bad "no /dev/kvm" "turn on virtualization (VT-x / SVM) in the BIOS"

id -nG | grep -qw incus-admin && ok "in incus-admin group" \
  || bad "not in incus-admin yet" "log out and back in"

incus info 2>/dev/null | grep -q qemu && ok "Incus can run VMs" \
  || bad "Incus has no QEMU driver" "re-run setup.sh"

incus storage show default >/dev/null 2>&1 && ok "storage pool: $(incus storage get default size)" \
  || bad "no storage pool" "re-run setup.sh"

incus network show incusbr0 >/dev/null 2>&1 && ok "incusbr0 exists (the gateway's internet)" \
  || bad "no incusbr0" "re-run setup.sh"

ip -d link show labnet 2>/dev/null | grep -q dummy && [ -z "$(ip -o addr show labnet)" ] \
  && ok "labnet: dummy interface, no host address" \
  || bad "labnet missing or has an address" "run lab/start.sh (it isn't kept across reboots)"

[ "$(incus profile device get lab eth0 nictype 2>/dev/null)" = macvlan ] &&
  [ "$(incus profile device get lab eth0 parent 2>/dev/null)" = labnet ] \
  && ok "lab profile: only NIC is macvlan on labnet" \
  || bad "lab profile missing or wrong" "re-run setup.sh"

[ "$(incus profile device get lab-gw eth1 parent 2>/dev/null)" = labnet ] \
  && ok "lab-gw profile: on labnet and incusbr0" \
  || bad "lab-gw profile missing or wrong" "re-run setup.sh"

! sudo nft list table inet lab_egress >/dev/null 2>&1 && [ ! -f /etc/systemd/system/lab-egress.service ] \
  && ok "no lab firewall rules or boot services on the host" \
  || bad "old host-side lab firewall still installed" "re-run setup.sh"

if command -v docker >/dev/null; then
  [ "$(sudo jq -r '."ip-forward-no-drop" // false' /etc/docker/daemon.json 2>/dev/null)" = true ] \
    && ok "Docker won't block the gateway's traffic" \
    || bad "Docker blocks the gateway's traffic" "re-run setup.sh"
fi

exit $FAIL
