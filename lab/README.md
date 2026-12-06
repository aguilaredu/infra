# lab

The sandbox where Claude Code runs with root: an Incus VM `lab` that can reach the
internet only through its own gateway container `lab-gw`, and only to allowlisted
domains over HTTP/HTTPS.

## Daily use

```sh
lab/create.sh            # build from scratch (also after changing host/, gateway/ profiles, CLAUDE.md)
lab/start.sh             # bring it up after a reboot (nothing starts at boot)
lab/push.sh <project>    # send ~/projects/<project> into the lab
ssh lab                  # work there; Zed: open remote ssh://lab
git fetch lab            # (in the project) pull Claude's branches out
lab/reset.sh             # fetch branches, back to the clean snapshot (~30s)
lab/status.sh            # is it contained right now? (read-only)
```

Site blocked? Add it to [`gateway/allowlist.txt`](gateway/allowlist.txt), run
`lab/gateway/apply.sh`. Claude in the VM reads [`CLAUDE.md`](CLAUDE.md) as
`~/.claude/CLAUDE.md`.

## Design: contained by layout

```
lab VM ──labnet── lab-gw container ──incusbr0 (Incus NAT)── internet
10.77.0.50        10.77.0.1
```

- **labnet** is a `dummy` interface on the host used only as the parent of two
  macvlan NICs (lab's and lab-gw's eth1). macvlan siblings talk to each other, but
  their traffic never enters the host's network stack: the host can't route it or
  answer it, whatever its firewall, `ip_forward` or `rp_filter` say. It has no
  address. It isn't persistent: `start.sh` creates it.
- **lab-gw** has IP forwarding **off**. Its own nftables (in its own network
  namespace) hands the lab's TCP 80/443 to Squid, and only for IPs that its dnsmasq
  resolved from allowlisted names. Everything else from the lab is dropped, except DNS
  to the gateway.
  - Squid passes allowlisted names (TLS SNI or `Host`), without decrypting anything,
    and refuses private destinations.
  - dnsmasq answers NXDOMAIN for every name that isn't allowlisted.
  - The gateway itself may contact nothing private except Incus's DNS and DHCP.
- **SSH** from the laptop goes through Incus (`incus exec lab -- nc localhost 22`),
  not the network. git, scp, `ssh -L` and Zed work through it.
- **On the host** there are only Incus objects (incusbr0, two profiles, the
  instances) and the dummy interface: no firewall rules, no boot or timer services.

### Why it fails closed

| If this breaks… | the lab… |
|---|---|
| labnet missing (e.g. after reboot) | can't start: Incus refuses the NIC |
| lab-gw stopped | has no network at all |
| lab-gw's firewall lost | gets nothing: forwarding is off, nothing redirects to Squid |
| Squid or dnsmasq down | no web, or no names |
| host firewall flushed | nothing changes: the host never sees labnet traffic |

Root in the lab can't change any of it: the gateway is another instance.

`create.sh` proves it from inside the VM with [`lab-check.sh`](lab-check.sh) and
stops the lab on any failure: allowlisted HTTPS works; other names (NXDOMAIN),
plain HTTP, bare IPs, SSH, outside DNS, the router, the host, the gateway's uplink,
the tailnet, traffic aimed at labnet's MAC and IPv6 neighbours all fail. The last
result is in `~/.cache/lab-check.log`; `status.sh` shows it.

### Known limits

- DNS for allowlisted names reaches the internet, so a tiny amount of data could be
  encoded into lookups of allowlisted domains.
- Allowlisted sites that host user content (GitHub, Docker Hub, registries) can
  still receive data. Keep tokens with write access out of the lab.
- Only HTTP/HTTPS: no git over SSH, no ping, no UDP/QUIC (clients fall back to TCP).

## Changing the allowlist

```sh
# inside the lab (or anywhere): edit, commit
vim lab/gateway/allowlist.txt && git commit -am "lab: allow example.org"
# on the laptop: review, pull, apply (no rebuild)
git pull && lab/gateway/apply.sh
```

See what gets refused: `incus exec lab-gw -- tail -f /var/log/squid/access.log`
(`TCP_DENIED`, `NONE_NONE/409`, or a `CONNECT <ip>:443` that never becomes a tunnel).
