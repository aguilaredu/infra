#!/bin/sh
# Back to the clean "ready" state in about 30 seconds.
# First saves Claude's branches from every project you've pushed into the lab.
# Only the VM is reset; the gateway keeps running with the current allowlist.
set -e
cd "$(dirname "$0")"

for d in "$HOME"/projects/*/; do
  git -C "$d" remote get-url lab >/dev/null 2>&1 || continue
  git -C "$d" fetch -q lab 2>/dev/null && echo "saved branches from $(basename "$d")"
done

incus stop -f lab 2>/dev/null || true
incus snapshot restore lab ready
./start.sh
until ssh -o ConnectTimeout=2 lab true 2>/dev/null; do sleep 2; done

echo "Lab is clean. Send projects back in with: lab/push.sh <name>"
