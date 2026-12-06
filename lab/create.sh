#!/bin/sh
# Build the lab from nothing. Replaces any existing lab VM.
# Safe to kill at any point: the next run cleans up and starts over.
#   lab/create.sh                        everything: host setup, VM, rule check
#   lab/create.sh --refresh              also re-download the base image (newer Ubuntu)
#   TAILNET_IP=100.x.y.z lab/create.sh   also prove a tailnet device is unreachable
set -e
cd "$(dirname "$0")"
die() { echo "❌ $1"; exit 1; }
say() { echo "== $1"; }

# 1. Make sure this machine can host the lab (safe if already done)
host/setup.sh

# 2. Clean up whatever an interrupted run left behind
say "cleaning up leftovers"
incus operation list --format csv 2>/dev/null | grep -i download | cut -d, -f1 |
  xargs -r -n1 incus operation delete 2>/dev/null || true
incus delete -f lab 2>/dev/null || true

# 3. The base image, downloaded once and kept as "lab-base".
#    Later runs skip this and build in seconds.
[ "${1:-}" = --refresh ] && incus image delete lab-base 2>/dev/null || true
if ! incus image info lab-base >/dev/null 2>&1; then
  say "downloading Ubuntu 24.04 (once; up to 15 min)"
  timeout 900 incus image copy images:ubuntu/24.04/cloud local: --alias lab-base --vm ||
    die "download failed or timed out. Check VPN/network, then re-run."
fi

# 4. A dedicated SSH key, used only for the lab
KEY="$HOME/.ssh/lab"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY" -C lab

# 5. The VM. The "lab" profile is its only profile, so labbr is its only network.
say "creating the VM"
mkdir -p "$HOME/.cache"
sed "s|__SSH_KEY__|$(cat "$KEY.pub")|" cloud-init.yaml > "$HOME/.cache/lab-cloud-init.yaml"
incus init lab-base lab --vm -p lab \
  -c cloud-init.user-data="$(cat "$HOME/.cache/lab-cloud-init.yaml")"
incus start lab

say "waiting for the VM to boot (up to 3 min)"
n=0
until incus exec lab -- true 2>/dev/null; do
  n=$((n + 1)); [ $n -gt 90 ] && die "VM didn't boot. Look: incus console lab --show-log"
  sleep 2
done

say "installing software inside the VM (up to 20 min)"
timeout 1200 incus exec lab -- cloud-init status --wait >/dev/null ||
  die "setup inside the VM failed or timed out (often network/VPN). Look: incus exec lab -- cloud-init status --long"

say "installing Claude's lab instructions (~/.claude/CLAUDE.md)"
incus exec lab -- su - dev -c 'mkdir -p ~/.claude'
DEV_UID=$(incus exec lab -- id -u dev)
DEV_GID=$(incus exec lab -- id -g dev)
incus file push vm-claude.md lab/home/dev/.claude/CLAUDE.md \
  --uid "$DEV_UID" --gid "$DEV_GID" --mode 0644

# 6. Prove the rules from inside. A test web server on this machine must NOT be
#    reachable from the VM. Fail = stop the VM and refuse to continue.
say "checking the rules from inside the VM"
ROUTER=$(ip route | awk '/^default/ {print $3; exit}')
LAN_IP=$(ip route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
ping -c1 -W2 "$ROUTER" >/dev/null 2>&1 ||
  echo "(note: your router ignores ping, so the router test proves nothing)"
python3 -m http.server 8765 --bind 0.0.0.0 >/dev/null 2>&1 &
WEB=$!
sleep 1
curl -s -m3 -o /dev/null http://127.0.0.1:8765/ || { kill $WEB; die "test server didn't start"; }
if ! incus exec lab -- sh -s -- "$ROUTER" 10.77.0.1 "$LAN_IP" "${TAILNET_IP:-}" < lab-check.sh; then
  kill $WEB
  incus stop -f lab
  die "rule check FAILED. The lab is stopped. Fix it before using the lab."
fi
kill $WEB

# 7. "ssh lab" from this machine. A new VM has a new host key, so start fresh.
cat > "$HOME/.ssh/lab.conf" <<EOF
Host lab
  HostName 10.77.0.50
  User dev
  IdentityFile $KEY
  IdentitiesOnly yes
  ForwardAgent no
  ForwardX11 no
  StrictHostKeyChecking accept-new
  UserKnownHostsFile ~/.ssh/known_hosts_lab
EOF
rm -f "$HOME/.ssh/known_hosts_lab"
# Put "Include ~/.ssh/lab.conf" at the top of ~/.ssh/config (works if it's empty or missing)
CFG="$HOME/.ssh/config"
if ! grep -q '^Include ~/.ssh/lab.conf' "$CFG" 2>/dev/null; then
  { echo 'Include ~/.ssh/lab.conf'; cat "$CFG" 2>/dev/null || true; } > "$CFG.new"
  mv "$CFG.new" "$CFG"
fi
chmod 600 "$CFG" "$HOME/.ssh/lab.conf"
timeout 30 ssh lab true || die "can't ssh into the lab"

# 8. Save this moment. reset.sh comes back here.
say "saving the clean state"
incus stop lab
incus snapshot create lab ready
incus start lab
n=0
until ssh -o ConnectTimeout=2 lab true 2>/dev/null; do
  n=$((n + 1)); [ $n -gt 60 ] && die "lab didn't come back after the snapshot"
  sleep 2
done

echo "✅ Lab ready. Next: lab/push.sh infra, then ssh lab"
