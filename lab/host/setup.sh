#!/bin/sh
# Prepare this machine to host the lab (any Ubuntu-based machine).
# Runs every step in order, then checks.
# Safe to re-run: a step that is already done does nothing.
set -e
cd "$(dirname "$0")"
for s in steps/*.sh; do
  echo "== $s"
  sh "$s"
done
./check.sh
