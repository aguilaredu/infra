# lab

Incus VM `lab`, the sandbox where Claude Code runs with root. It is on an
Incus-managed bridge (gateway `10.77.0.1`, VM `10.77.0.50`) behind the home router
`192.168.1.1`.

## Daily use

```sh
lab/create.sh            # build from scratch (also after changing host/ or vm-claude.md)
lab/push.sh <project>    # send ~/projects/<project> into the lab
ssh lab                  # work there; Zed: open remote ssh://lab
git fetch lab            # (in the project) pull Claude's branches out
lab/reset.sh             # fetch branches, back to the clean snapshot (~30s)
```

Site blocked? Add it to `host/files/egress-allowlist.txt`, run `lab/host/setup.sh`.
Claude in the VM reads [`vm-claude.md`](vm-claude.md) as `~/.claude/CLAUDE.md`.

## Security model

- The VM boundary (KVM) is the main isolation. There are no host folders shared
  into the VM.
- The VM cannot reach the home LAN (`192.168.1.0/24`) or other private ranges,
  and it can reach the host only for DNS and DHCP.
- **Egress allowlist** ([`host/steps/40-egress.sh`](host/steps/40-egress.sh)):
  the VM can reach only the domains in
  [`host/files/egress-allowlist.txt`](host/files/egress-allowlist.txt), plus
  their subdomains. `create.sh` applies it (through `host/setup.sh`) before the VM
  is built, and `lab-check.sh` fails if a non-allowlisted site is reachable.

## Changing the allowlist

No VM rebuild needed; `host/setup.sh` is safe to rerun.

```sh
# inside the VM: edit, commit
vim lab/host/files/egress-allowlist.txt && git commit -am "lab: allow example.org"

# on the host: pull and apply
git pull
lab/host/setup.sh
```

See what gets blocked: `journalctl -kf --grep lab-egress-drop`.
Emergency off switch: `sudo nft delete table inet lab_egress` (lasts until the
next reboot or the next `setup.sh`).

## How the allowlist works

Incus' dnsmasq, the VM's only DNS server, adds the IPs it resolves for
allowlisted domains to nftables sets. A forward-chain filter then lets the VM
reach only those IPs (tcp 22/80/443, udp 123/443). IP allowlists alone can't
work for GitHub, npm, PyPI or Docker Hub, because they sit behind CDNs whose
IPs change.

Known limits: DNS queries themselves still leave the VM, so small amounts of
data could be tunnelled over DNS. Allowlisted sites that host user content
(GitHub, Docker Hub) can still receive data.
