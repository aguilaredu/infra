#!/usr/bin/env bash
# Migration 001: restrict egress of the `lab` Incus VM to an allowlist of domains.
#
# Run on the HOST (not inside the VM). Idempotent: rerun after editing
# lab/egress/allowlist.txt and the firewall syncs to the new list. No VM rebuild.
#
# How it works
#   1. Incus' own dnsmasq (the VM's DNS server, the bridge gateway) gets one
#      `nftset=` line per allowlisted domain. Whenever it answers a query for an
#      allowlisted domain or its subdomains, it adds the resolved IPs to the
#      nftables sets inet lab_egress allow4/allow6.
#   2. The table `inet lab_egress` lets traffic forwarded from the bridge reach
#      only IPs in those sets (tcp 22/80/443, udp 123/443). It always rejects
#      private/LAN ranges, which also stops DNS-rebinding tricks. Traffic from the
#      bridge to the host itself is limited to DNS and DHCP.
#   3. A systemd unit reloads the table at boot, before Incus starts.
#
# Usage
#   sudo lab/migrations/001-egress-allowlist.sh             apply or sync (default)
#   sudo lab/migrations/001-egress-allowlist.sh --dry-run   show and validate, change nothing
#   sudo lab/migrations/001-egress-allowlist.sh --status    show the current state and recent drops
#   sudo lab/migrations/001-egress-allowlist.sh --rollback  remove everything this script added
#
# Overrides (environment): INSTANCE=lab  NET=<incus bridge>  ALLOWLIST=<file>
set -euo pipefail

INSTANCE="${INSTANCE:-lab}"
NET="${NET:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ALLOWLIST="${ALLOWLIST:-$SCRIPT_DIR/../egress/allowlist.txt}"
TABLE=lab_egress
STATE_DIR=/etc/lab-egress
NFT_FILE="$STATE_DIR/$TABLE.nft"
UNIT_NAME=lab-egress.service
UNIT_FILE="/etc/systemd/system/$UNIT_NAME"
MARKER="#inet#${TABLE}#"   # every dnsmasq line we own contains this

MODE=apply
case "${1:-}" in
  ""|--apply) MODE=apply ;;
  --dry-run)  MODE=dry-run ;;
  --status)   MODE=status ;;
  --rollback) MODE=rollback ;;
  -h|--help)  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit 0 ;;
  *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
esac

# ---------------------------------------------------------------- helpers ----
c_bold=$'\e[1m'; c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_off=$'\e[0m'
[[ -t 1 ]] || { c_bold=; c_red=; c_grn=; c_yel=; c_off=; }
step() { printf '\n%s==> %s%s\n' "$c_bold" "$*" "$c_off"; }
ok()   { printf '  %s✓%s %s\n' "$c_grn" "$c_off" "$*"; }
warn() { printf '  %s!%s %s\n' "$c_yel" "$c_off" "$*"; }
die()  { printf '%sERROR:%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }

if [[ $EUID -ne 0 ]]; then
  exec sudo -E -- "$0" "$@"
fi

for bin in incus nft python3; do
  command -v "$bin" >/dev/null || die "'$bin' not found. Run this on the Incus host, not inside the VM."
done
NFT_BIN="$(command -v nft)"

# Print one field (dotted path) from a JSON document on stdin.
json() {
  python3 -c '
import json, sys
d = json.load(sys.stdin)
for k in sys.argv[1].split("."):
    d = d.get(k, {}) if isinstance(d, dict) else {}
if isinstance(d, list):
    print("\n".join(map(str, d)))
elif d not in ({}, None):
    print(str(d).lower() if isinstance(d, bool) else d)
' "$1"
}

detect_network() {
  [[ -n "$NET" ]] && return
  incus info "$INSTANCE" >/dev/null 2>&1 || die "Incus instance '$INSTANCE' not found (set INSTANCE=...)."
  local nets
  nets="$(incus query "/1.0/instances/$INSTANCE" | python3 -c '
import json, sys
devs = json.load(sys.stdin).get("expanded_devices", {})
for name, d in sorted(devs.items()):
    if d.get("type") == "nic" and (d.get("network") or d.get("parent")):
        print(d.get("network") or d.get("parent"))
' 2>/dev/null || true)"
  [[ -n "$nets" ]] || die "Could not detect the network of '$INSTANCE'. Set NET=<bridge name>."
  if [[ "$(wc -l <<<"$nets")" -gt 1 ]]; then
    die "'$INSTANCE' has several NICs ($(tr '\n' ' ' <<<"$nets")). Set NET=<bridge name>."
  fi
  NET="$nets"
}

check_network() {
  local info
  info="$(incus query "/1.0/networks/$NET")" || die "Incus network '$NET' not found."
  [[ "$(json managed <<<"$info")" == "true" ]] \
    || die "'$NET' is not an Incus-managed network. This migration relies on its dnsmasq."
  [[ "$(json type <<<"$info")" == "bridge" ]] \
    || die "'$NET' is not a bridge network (type: $(json type <<<"$info"))."
  GW4="$(incus network get "$NET" ipv4.address 2>/dev/null || true)"
  USED_BY="$(json used_by <<<"$info" | sed 's#^/1.0/##' | tr '\n' ' ')"
}

check_dnsmasq_nftset() {
  command -v dnsmasq >/dev/null || die "dnsmasq not found on the host (Incus needs it for managed bridges)."
  if ! dnsmasq --version | tr ' ' '\n' | grep -qx 'nftset'; then
    die "This host's dnsmasq was built without nftset support (dnsmasq --version shows 'no-nftset').
       dnsmasq 2.87 or newer with nftset support is needed (Ubuntu 24.04 and Debian 12 have it)."
  fi
}

read_allowlist() {
  [[ -f "$ALLOWLIST" ]] || die "Allowlist not found: $ALLOWLIST"
  DOMAINS=()
  local line n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%%#*}"; line="${line//[[:space:]]/}"
    [[ -z "$line" ]] && continue
    line="${line#\*.}"; line="${line%.}"; line="${line,,}"
    [[ "$line" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$ ]] \
      || die "$ALLOWLIST:$n: '$line' is not a valid domain"
    DOMAINS+=("$line")
  done <"$ALLOWLIST"
  [[ ${#DOMAINS[@]} -gt 0 ]] || die "Allowlist is empty; refusing to cut the VM off completely."
  mapfile -t DOMAINS < <(printf '%s\n' "${DOMAINS[@]}" | sort -u)
}

render_dnsmasq_lines() {
  local d
  for d in "${DOMAINS[@]}"; do
    printf 'nftset=/%s/4#inet#%s#allow4,6#inet#%s#allow6\n' "$d" "$TABLE" "$TABLE"
  done
}

render_nft() {
  cat <<EOF
#!$NFT_BIN -f
# Generated by lab/migrations/001-egress-allowlist.sh. Do not edit by hand:
# change lab/egress/allowlist.txt in the infra repo and rerun the migration.
# Instance: $INSTANCE   Bridge: $NET   Generated: $(date -u +%FT%TZ)

table inet $TABLE
delete table inet $TABLE

table inet $TABLE {
	# Filled at runtime by Incus' dnsmasq (raw.dnsmasq nftset=) with the IPs
	# of allowlisted domains. Recreating this table empties them.
	set allow4 { type ipv4_addr; }
	set allow6 { type ipv6_addr; }

	# Never reachable from the VM, even if an allowlisted name resolves here.
	set never4 {
		type ipv4_addr; flags interval
		elements = { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
		             169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16,
		             198.18.0.0/15, 224.0.0.0/3 }
	}
	set never6 {
		type ipv6_addr; flags interval
		elements = { ::/127, ::ffff:0:0/96, 64:ff9b::/96, fc00::/7, fe80::/10, ff00::/8 }
	}

	# VM -> anywhere beyond the host (routed traffic).
	chain forward {
		type filter hook forward priority filter - 5; policy accept;
		iifname "$NET" jump from_lab
	}

	chain from_lab {
		ct state established,related accept
		ct state invalid drop
		ip  daddr @never4 counter reject with icmpx admin-prohibited
		ip6 daddr @never6 counter reject with icmpx admin-prohibited
		ip  daddr @allow4 tcp dport { 22, 80, 443 } counter accept
		ip  daddr @allow4 udp dport { 123, 443 }    counter accept
		ip6 daddr @allow6 tcp dport { 22, 80, 443 } counter accept
		ip6 daddr @allow6 udp dport { 123, 443 }    counter accept
		limit rate 10/minute burst 20 packets log prefix "lab-egress-drop: " level info
		counter reject with icmpx admin-prohibited
	}

	# VM -> the host itself: only DNS, DHCP and the ICMP needed for networking.
	chain input {
		type filter hook input priority filter - 5; policy accept;
		iifname "$NET" jump lab_to_host
	}

	chain lab_to_host {
		ct state established,related accept
		meta l4proto { icmp, ipv6-icmp } accept
		udp dport { 53, 67, 547 } accept
		tcp dport 53 accept
		limit rate 10/minute burst 20 packets log prefix "lab-egress-host-drop: " level info
		counter reject with icmpx admin-prohibited
	}
}
EOF
}

render_unit() {
  cat <<EOF
[Unit]
Description=Egress allowlist firewall for Incus instance '$INSTANCE' (infra lab/migrations/001)
# nftables.service runs 'flush ruleset', so load after it, and before Incus
# starts instances so the VM is never up without the filter.
After=nftables.service
Before=incus.service incus-startup.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$NFT_BIN -f $NFT_FILE
ExecStop=$NFT_BIN delete table inet $TABLE

[Install]
WantedBy=multi-user.target
EOF
}

current_raw_dnsmasq() { incus network get "$NET" raw.dnsmasq 2>/dev/null || true; }

# The raw.dnsmasq value with our lines replaced by $1 (empty means remove ours).
merged_raw_dnsmasq() {
  { current_raw_dnsmasq | grep -vF -- "$MARKER" || true; printf '%s\n' "$1"; } | sed '/^[[:space:]]*$/d'
}

vm_exec() { timeout 20 incus exec "$INSTANCE" -- "$@"; }

vm_running() { [[ "$(incus list "$INSTANCE" -c s -f csv 2>/dev/null)" == "RUNNING" ]]; }

flush_vm_dns() {
  if vm_running && vm_exec resolvectl flush-caches >/dev/null 2>&1; then
    ok "Flushed the VM's DNS cache, so names resolve again through dnsmasq and fill the sets"
  else
    warn "Could not flush the VM's DNS cache (VM stopped or no incus-agent)."
    warn "Inside the VM run: sudo resolvectl flush-caches"
  fi
}

smoke_test() {
  step "Smoke test from inside the VM"
  if ! vm_running; then warn "VM '$INSTANCE' is not running; skipping."; return 0; fi
  local url code fails=0
  for url in https://api.anthropic.com https://github.com https://pypi.org/simple/; do
    code="$(vm_exec curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$url" 2>/dev/null || true)"
    if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then ok "allowed  $url  (HTTP $code)"
    else warn "FAILED   $url should be reachable (got '${code:-none}')"; fails=$((fails + 1)); fi
  done
  for url in https://example.com https://1.1.1.1 http://192.168.1.1; do
    code="$(vm_exec curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || true)"
    if [[ -z "$code" || "$code" == "000" ]]; then ok "blocked  $url"
    else warn "LEAK     $url answered HTTP $code but should be blocked"; fails=$((fails + 1)); fi
  done
  if ! nft list set inet "$TABLE" allow4 | grep -q 'elements ='; then
    warn "Set allow4 is still empty: dnsmasq is not filling it. See TROUBLESHOOTING below."
    fails=$((fails + 1))
  else
    ok "dnsmasq is filling the allow4 set"
  fi
  return "$fails"
}

print_troubleshooting() {
  cat <<EOF

${c_bold}TROUBLESHOOTING${c_off}
  * Set stays empty: check whether AppArmor blocks Incus' dnsmasq from talking to netfilter:
      journalctl -k --since -10min | grep -i 'apparmor.*dnsmasq'
      grep -i nftset /var/log/incus/dnsmasq.$NET.log 2>/dev/null; journalctl -u incus --since -10min | grep -i dnsmasq
  * The VM lost access to something it needs: watch what gets dropped,
      journalctl -kf --grep lab-egress-drop
    add the domain to lab/egress/allowlist.txt, commit it, pull here and rerun.
  * Emergency off switch (immediate, no rebuild):
      sudo nft delete table inet $TABLE         # until the next reboot
      sudo $0 --rollback                         # permanently
EOF
}

# ------------------------------------------------------------------ modes ----
detect_network
check_network

if [[ "$MODE" == status ]]; then
  step "Instance '$INSTANCE' on bridge '$NET' (gateway ${GW4:-?})"
  systemctl is-enabled "$UNIT_NAME" >/dev/null 2>&1 && ok "$UNIT_NAME enabled" || warn "$UNIT_NAME not installed or not enabled"
  if nft list table inet "$TABLE" >/dev/null 2>&1; then
    ok "nft table inet $TABLE loaded"
    nft list chain inet "$TABLE" from_lab | grep -E 'counter' | sed 's/^\s*/    /'
    printf '    allow4: %s IPs, allow6: %s IPs\n' \
      "$(nft list set inet "$TABLE" allow4 | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | wc -l)" \
      "$(nft list set inet "$TABLE" allow6 | sed -n '/elements/,$p' | grep -oE '[0-9a-f]{1,4}(:[0-9a-f]{0,4}){2,7}' | wc -l)"
  else
    warn "nft table inet $TABLE NOT loaded: the VM's egress is NOT filtered"
  fi
  printf '    dnsmasq allowlist lines: %s\n' "$(current_raw_dnsmasq | grep -cF -- "$MARKER" || true)"
  step "Last 15 dropped connections"
  journalctl -k --no-pager -n 15 --grep 'lab-egress' 2>/dev/null | sed 's/^/    /' || echo "    (none)"
  exit 0
fi

if [[ "$MODE" == rollback ]]; then
  step "Rolling back migration 001 for '$INSTANCE' / '$NET'"
  if [[ -f "$UNIT_FILE" ]]; then
    systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
    rm -f "$UNIT_FILE"; systemctl daemon-reload; ok "Removed $UNIT_NAME"
  fi
  nft delete table inet "$TABLE" 2>/dev/null && ok "Deleted nft table inet $TABLE" || ok "nft table already gone"
  new="$(merged_raw_dnsmasq "")"
  if [[ "$new" != "$(current_raw_dnsmasq)" ]]; then
    incus network set "$NET" raw.dnsmasq "$new"; ok "Removed nftset lines from $NET raw.dnsmasq"
  fi
  rm -rf "$STATE_DIR"
  cat <<EOF

${c_bold}Done.${c_off} The VM's egress is back to how it was before migration 001.
Your earlier LAN/host isolation (outside this repo) is untouched.
EOF
  exit 0
fi

check_dnsmasq_nftset
read_allowlist
DNSMASQ_LINES="$(render_dnsmasq_lines)"
NFT_RULES="$(render_nft)"

step "Plan: instance '$INSTANCE', bridge '$NET' (gateway ${GW4:-?})"
printf '    %d allowlisted domains: %s\n' "${#DOMAINS[@]}" "$(printf '%s ' "${DOMAINS[@]}")"
other="$(tr ' ' '\n' <<<"$USED_BY" | grep -vE "^instances/${INSTANCE}([?].*)?$|^profiles/|^$" || true)"
if [[ -n "$other" ]]; then
  warn "The filter applies to EVERYTHING on bridge '$NET'. Other users of it:"
  sed 's/^/      /' <<<"$other"
fi

step "Validating nftables rules (nft -c, nothing applied)"
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
printf '%s\n' "$NFT_RULES" >"$tmp"
nft -c -f "$tmp" || die "Generated nft rules failed validation (see above)."
ok "Rules are valid"

if [[ "$MODE" == dry-run ]]; then
  step "Would write $NFT_FILE"; sed 's/^/    /' "$tmp"
  step "Would set raw.dnsmasq on '$NET' to"; merged_raw_dnsmasq "$DNSMASQ_LINES" | sed 's/^/    /'
  step "Would install $UNIT_FILE"; render_unit | sed 's/^/    /'
  printf '\nDry run only; nothing changed. Rerun without --dry-run to apply.\n'
  exit 0
fi

step "Applying"
# 1) dnsmasq first: until the table exists it only logs harmless set errors.
new="$(merged_raw_dnsmasq "$DNSMASQ_LINES")"
if [[ "$new" != "$(current_raw_dnsmasq)" ]]; then
  incus network set "$NET" raw.dnsmasq "$new"
  ok "Updated raw.dnsmasq on '$NET' (Incus restarted its dnsmasq)"
else
  ok "raw.dnsmasq already up to date"
fi

# 2) Firewall: install and load atomically (replaces any previous version).
install -d -m 0755 "$STATE_DIR"
install -m 0644 "$tmp" "$NFT_FILE"
nft -f "$NFT_FILE"
ok "Loaded nft table inet $TABLE (sets start empty and fill as the VM resolves names)"

# 3) Persist across reboots.
unit_new="$(render_unit)"
if [[ ! -f "$UNIT_FILE" ]] || [[ "$unit_new" != "$(cat "$UNIT_FILE")" ]]; then
  printf '%s\n' "$unit_new" >"$UNIT_FILE"
  systemctl daemon-reload
fi
systemctl enable "$UNIT_NAME" >/dev/null 2>&1
systemctl start "$UNIT_NAME" >/dev/null 2>&1 || true   # no-op if already active
ok "Persisted via $UNIT_NAME (enabled at boot)"

# 4) The VM's resolver cache holds IPs that were never put in the sets.
flush_vm_dns

fails=0
smoke_test || fails=$?

if [[ "$fails" -gt 0 ]]; then
  printf '\n%s%d smoke test(s) failed.%s The filter IS active. Fix it or roll back:\n' "$c_yel" "$fails" "$c_off"
  print_troubleshooting
  exit 1
fi

cat <<EOF

${c_bold}${c_grn}Done.${c_off} VM '$INSTANCE' can now reach only the ${#DOMAINS[@]} allowlisted domains (and subdomains).

${c_bold}NEXT STEPS${c_off}
  1. In your Claude session in the VM, confirm it still works (send any message).
     A few minutes of 'connection refused' to some site is expected the first time
     a tool needs a domain that isn't listed yet.
  2. Watch for legitimate traffic being blocked during normal work:
       journalctl -kf --grep lab-egress-drop
     The log shows IPs, not names. To find the name, inside the VM run
       sudo journalctl -u systemd-resolved   or retry the failing command with -v.
  3. To allow a new domain: edit lab/egress/allowlist.txt in the VM, commit it,
     then on this host: git pull && sudo $0
  4. Check the state any time:  sudo $0 --status
  5. Reboot test (optional): reboot the host, then run --status. The table should
     be loaded before the VM starts.

${c_bold}KNOWN LIMITS${c_off}
  * DNS lookups themselves still go out through dnsmasq, so a determined attacker
    could tunnel small amounts of data over DNS. Blocking that would mean making
    dnsmasq answer only allowlisted names (a possible migration 002).
  * Allowlisted sites that host user content (github.com, docker.io, ...) can
    still receive data. Keep tokens with write access out of the VM.
  * Ping (ICMP) from the VM to the internet is now blocked. This is expected.
EOF
print_troubleshooting
