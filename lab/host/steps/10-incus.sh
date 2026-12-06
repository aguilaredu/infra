#!/bin/sh
# Incus, able to run VMs. Safe to re-run.
set -e
cd "$(dirname "$0")/.."

# Incus + what VMs need (QEMU, disk tools, UEFI firmware)
sudo apt-get install -y incus qemu-system-x86 qemu-utils ovmf

# Incus only notices QEMU after a restart
incus info 2>/dev/null | grep -q qemu || sudo systemctl restart incus

# Use incus without sudo (takes effect after logging out and back in)
sudo usermod -aG incus-admin,kvm "$USER"

# First time only: a btrfs storage pool (fast snapshots and resets)
sudo incus storage show default >/dev/null 2>&1 ||
  sudo incus admin init --preseed < files/incus-preseed.yaml

# Room for the lab. The pool file only grows as it's used; this never shrinks it.
sudo incus storage set default size=120GiB
