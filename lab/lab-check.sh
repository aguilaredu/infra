#!/bin/sh
# Runs INSIDE the lab VM (create.sh does this). Proves the rules:
# allowlisted sites work, everything else on the internet is blocked,
# and nothing of yours answers.
# Usage: lab-check.sh <router-ip> <host-bridge-ip> <host-lan-ip> [tailnet-ip]
# create.sh runs a test web server on the host at port 8765 while this runs.
FAIL=0
pings() { ping -c1 -W2 "$1" >/dev/null 2>&1; }
web()   { curl -s -m3 -o /dev/null "http://$1:8765/"; }

if curl -fsS -m 8 -o /dev/null https://github.com; then echo "✅ allowlisted site works (github.com)"
else echo "❌ github.com unreachable"; FAIL=1; fi

if curl -s -m 5 -o /dev/null https://example.com; then echo "❌ example.com reachable: egress allowlist not applied"; FAIL=1
else echo "✅ non-allowlisted site blocked (example.com)"; fi

if pings "$1"; then echo "❌ router $1 reachable"; FAIL=1
else echo "✅ router blocked"; fi

if web "$2"; then echo "❌ host reachable on the lab bridge ($2)"; FAIL=1
else echo "✅ host blocked on the lab bridge"; fi

if web "$3"; then echo "❌ host reachable on its LAN address ($3)"; FAIL=1
else echo "✅ host blocked on its LAN address"; fi

if [ -n "$4" ]; then
  if pings "$4"; then echo "❌ tailnet $4 reachable"; FAIL=1
  else echo "✅ tailnet blocked"; fi
fi

exit $FAIL
