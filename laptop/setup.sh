#!/bin/sh
# Set up this laptop. Runs every step in order.
# Safe to re-run: a step that is already done does nothing.
set -e
cd "$(dirname "$0")"
for s in steps/*.sh; do
  echo "== $s"
  sh "$s"
done
