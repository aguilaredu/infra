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

[ "$(incus network get labbr security.acls 2>/dev/null)" = lab ] && ok "lab network has its rules" \
  || bad "lab network missing or without rules" "re-run setup.sh"

[ "$(incus profile device get lab eth0 network 2>/dev/null)" = labbr ] && ok "lab profile uses only labbr" \
  || bad "lab profile missing or wrong" "re-run setup.sh"

sudo nft list table inet lab_egress >/dev/null 2>&1 && ok "egress allowlist firewall loaded" \
  || bad "egress allowlist firewall NOT loaded: the lab can reach the whole internet" "re-run setup.sh"

systemctl is-enabled lab-egress.service >/dev/null 2>&1 && ok "egress firewall loads at boot" \
  || bad "lab-egress.service not enabled" "re-run setup.sh"

[ "$(incus network get labbr raw.dnsmasq 2>/dev/null | grep -c '^nftset=')" -gt 0 ] && ok "lab DNS fills the allowlist" \
  || bad "lab DNS has no allowlist (nftset) lines" "re-run setup.sh"

if command -v docker >/dev/null; then
  [ "$(sudo jq -r '."ip-forward-no-drop" // false' /etc/docker/daemon.json 2>/dev/null)" = true ] \
    && ok "Docker won't block lab traffic" \
    || bad "Docker blocks lab traffic" "re-run setup.sh"
fi

exit $FAIL
