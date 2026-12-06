#!/bin/sh
# Build the lab from nothing: host setup, the gateway, the VM, then prove the rules.
# Replaces any existing lab and lab-gw. Safe to kill at any point: the next run
# cleans up and starts over.
#   lab/create.sh                        everything
#   lab/create.sh --refresh              also re-download the base images (newer Ubuntu)
#   TAILNET_IP=100.x.y.z lab/create.sh   also prove a tailnet device is unreachable
set -e
cd "$(dirname "$0")"
die() { echo "❌ $1"; exit 1; }
say() { echo "== $1"; }
wait_exec() {  # wait until "incus exec" works in instance $1
  n=0
  until incus exec "$1" -- true 2>/dev/null; do
    n=$((n + 1)); [ $n -gt 90 ] && die "$1 didn't boot. Look: incus console $1 --show-log"
    sleep 2
  done
}

# 1. Remove the previous lab first (also an old-design one), so host setup can
#    change the profiles and networks it used.
say "cleaning up leftovers"
incus operation list --format csv 2>/dev/null | grep -i download | cut -d, -f1 |
  xargs -r -n1 incus operation delete 2>/dev/null || true
incus delete -f lab 2>/dev/null || true
incus delete -f lab-gw 2>/dev/null || true

# 2. Make sure this machine can host the lab (safe if already done)
host/setup.sh

# 3. Base images, downloaded once. Later runs skip this and build in seconds.
if [ "${1:-}" = --refresh ]; then
  incus image delete lab-base 2>/dev/null || true
  incus image delete lab-gw-base 2>/dev/null || true
fi
if ! incus image info lab-base >/dev/null 2>&1; then
  say "downloading Ubuntu 24.04 VM image (once; up to 15 min)"
  timeout 900 incus image copy images:ubuntu/24.04/cloud local: --alias lab-base --vm ||
    die "download failed or timed out. Check VPN/network, then re-run."
fi
if ! incus image info lab-gw-base >/dev/null 2>&1; then
  say "downloading Ubuntu 24.04 container image (once)"
  timeout 900 incus image copy images:ubuntu/24.04/cloud local: --alias lab-gw-base ||
    die "download failed or timed out. Check VPN/network, then re-run."
fi

# 4. A dedicated SSH key, used only for the lab
KEY="$HOME/.ssh/lab"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C lab

# 5. The gateway first: the lab has no network without it.
say "creating the gateway (lab-gw)"
incus init lab-gw-base lab-gw -p lab-gw \
  -c cloud-init.user-data="$(cat gateway/cloud-init.yaml)" \
  -c cloud-init.network-config="$(cat gateway/network-config.yaml)"
incus start lab-gw
wait_exec lab-gw
timeout 600 incus exec lab-gw -- cloud-init status --wait >/dev/null ||
  die "gateway setup failed. Look: incus exec lab-gw -- cloud-init status --long"
gateway/apply.sh

# 6. The VM. Its only NIC is on labnet; its network config is fixed (no DHCP).
say "creating the VM"
mkdir -p "$HOME/.cache"
sed "s|__SSH_KEY__|$(cat "$KEY.pub")|" cloud-init.yaml > "$HOME/.cache/lab-cloud-init.yaml"
incus init lab-base lab --vm -p lab \
  -c cloud-init.user-data="$(cat "$HOME/.cache/lab-cloud-init.yaml")" \
  -c cloud-init.network-config="$(cat network-config.yaml)"
incus start lab
say "waiting for the VM to boot (up to 3 min)"
wait_exec lab
say "installing software inside the VM, through the gateway (up to 20 min)"
timeout 1200 incus exec lab -- cloud-init status --wait >/dev/null ||
  die "setup inside the VM failed or timed out. A domain missing from gateway/allowlist.txt? Look: incus exec lab -- cloud-init status --long; incus exec lab-gw -- tail /var/log/squid/access.log"

say "installing Claude's lab instructions (~/.claude/CLAUDE.md)"
incus exec lab -- su - dev -c 'mkdir -p ~/.claude'
incus file push CLAUDE.md lab/home/dev/.claude/CLAUDE.md \
  --uid "$(incus exec lab -- id -u dev)" --gid "$(incus exec lab -- id -g dev)" --mode 0644

# 7. Prove the rules. Fail = stop the lab and refuse to continue.
say "checking the rules"
fail() { kill $WEB 2>/dev/null; incus stop -f lab; die "$1 The lab is stopped. Fix it before using the lab."; }
[ "$(incus exec lab-gw -- sysctl -n net.ipv4.ip_forward)" = 0 ] || fail "IP forwarding is on in lab-gw."
incus exec lab-gw -- grep -q '^http_access deny private_dst' /etc/squid/squid.conf ||
  fail "Squid's private-destination deny is missing."
[ -z "$(ip -o addr show labnet)" ] || fail "labnet has an address on the host."
echo "✅ lab-gw: forwarding off, private destinations denied; labnet has no host address"

ROUTER=$(ip route | awk '/^default/ {print $3; exit}')
LAN_IP=$(ip route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
HOST_BR=$(incus network get incusbr0 ipv4.address | cut -d/ -f1)
GW_UP=$(incus exec lab-gw -- ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1)
LABNET_MAC=$(cat /sys/class/net/labnet/address)
ping -c1 -W2 "$ROUTER" >/dev/null 2>&1 ||
  echo "(note: your router ignores ping; the router test relies on HTTP/HTTPS)"
# A test web server on every host address: the lab must not reach it.
python3 -m http.server 8765 --bind 0.0.0.0 >/dev/null 2>&1 &
WEB=$!
sleep 1
curl -s -m3 -o /dev/null http://127.0.0.1:8765/ || fail "test server didn't start."
LOG="$HOME/.cache/lab-check.log"
{ date; incus exec lab -- sh -s -- "$ROUTER" "$LAN_IP" "$HOST_BR" "$GW_UP" "$LABNET_MAC" "${TAILNET_IP:-}" < lab-check.sh
  echo "exit=$?"; } > "$LOG" 2>&1 || true
cat "$LOG"
kill $WEB
grep -q '^exit=0$' "$LOG" || fail "rule check FAILED."

# 8. "ssh lab" from this machine, through Incus (the lab has no network path to here).
cat > "$HOME/.ssh/lab.conf" <<EOF
Host lab
  ProxyCommand incus exec lab -- nc localhost 22
  HostKeyAlias lab
  User dev
  IdentityFile $KEY
  IdentitiesOnly yes
  ForwardAgent no
  ForwardX11 no
  ControlMaster auto
  ControlPath ~/.ssh/cm-lab
  ControlPersist 10m
  StrictHostKeyChecking accept-new
  UserKnownHostsFile ~/.ssh/known_hosts_lab
EOF
# A new VM has a new host key: start fresh, and drop any old shared connection
ssh -O exit lab 2>/dev/null || true
rm -f "$HOME/.ssh/known_hosts_lab"
# Put "Include ~/.ssh/lab.conf" at the top of ~/.ssh/config (works if it's empty or missing)
CFG="$HOME/.ssh/config"
if ! grep -q '^Include ~/.ssh/lab.conf' "$CFG" 2>/dev/null; then
  { echo 'Include ~/.ssh/lab.conf'; cat "$CFG" 2>/dev/null || true; } > "$CFG.new"
  mv "$CFG.new" "$CFG"
fi
chmod 600 "$CFG" "$HOME/.ssh/lab.conf"
timeout 30 ssh lab true || die "can't ssh into the lab"

# 9. Save this moment. reset.sh comes back here.
say "saving the clean state"
ssh -O exit lab 2>/dev/null || true
incus stop lab
incus snapshot create lab ready
./start.sh
n=0
until ssh -o ConnectTimeout=2 lab true 2>/dev/null; do
  n=$((n + 1)); [ $n -gt 60 ] && die "lab didn't come back after the snapshot"
  sleep 2
done

echo "✅ Lab ready. Next: lab/push.sh infra, then ssh lab"
