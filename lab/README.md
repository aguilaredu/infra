# lab

Incus VM `lab`, the sandbox where Claude Code runs with root. It is on an
Incus-managed bridge (gateway `10.77.0.1`, VM `10.77.0.50`) behind the home router
`192.168.1.1`.

## Security model

- The VM boundary (KVM) is the main isolation. There are no host folders shared
  into the VM.
- The VM cannot reach the home LAN (`192.168.1.0/24`) or other private ranges,
  and it can reach the host only for DNS and DHCP.
- **Egress allowlist** (migration 001): the VM can reach only the domains in
  [`egress/allowlist.txt`](egress/allowlist.txt), plus their subdomains.

## Migrations

Migrations are run **on the host**, change a running setup in place (no VM
rebuild), and are safe to rerun.

| # | Script | What it does |
|---|--------|--------------|
| 001 | [`migrations/001-egress-allowlist.sh`](migrations/001-egress-allowlist.sh) | Domain allowlist for VM egress: dnsmasq `nftset=` plus nft table `inet lab_egress`, persisted by `lab-egress.service` |

### Workflow

```sh
# inside the VM: edit, commit
vim lab/egress/allowlist.txt && git commit -am "lab: allow example.org"

# on the host: pull, then preview and apply
git pull
sudo lab/migrations/001-egress-allowlist.sh --dry-run
sudo lab/migrations/001-egress-allowlist.sh
sudo lab/migrations/001-egress-allowlist.sh --status
```

Emergency off switch: `sudo nft delete table inet lab_egress` (lasts until the
next reboot), or `--rollback` to remove it permanently.

### How the allowlist works

Incus' dnsmasq, the VM's only DNS server, adds the IPs it resolves for
allowlisted domains to nftables sets. A forward-chain filter then lets the VM
reach only those IPs (tcp 22/80/443, udp 123/443). IP allowlists alone can't
work for GitHub, npm, PyPI or Docker Hub, because they sit behind CDNs whose
IPs change.

Known limits: DNS queries themselves still leave the VM, so small amounts of
data could be tunnelled over DNS. Allowlisted sites that host user content
(GitHub, Docker Hub) can still receive data.
