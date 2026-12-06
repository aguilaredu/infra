# Lab

A sandbox VM where Claude has full root and nothing real: no secrets, no real data,
no route to the LAN, the host machine or the tailnet. Only the internet.

Works on any Ubuntu-based machine (Ubuntu 24.04, Mint 22, ...).

    lab/create.sh         build everything from nothing (host setup, VM, rule check)
    lab/reset.sh          back to clean in ~30 s (saves Claude's branches first)
    lab/push.sh <name>    send ~/projects/<name> into the lab
    ssh lab               get in

Get Claude's work back: `git fetch lab` in the project, review, merge.

## Why it's safe

The rules are part of Incus's own configuration, not a script that runs at boot:

- Network `labbr` carries the ACL `lab`: internet allowed, private ranges rejected,
  SSH in only from the host. Anything not allowed is rejected.
- Profile `lab` is the VM's only profile, so `labbr` is its only network,
  with MAC and IPv4 anti-spoofing on.
- `create.sh` proves it from inside the VM and stops the VM if any check fails.

`host/` prepares the machine (Incus, the network, rules and profile, a Docker setting).
create.sh runs it for you; `lab/host/check.sh` shows ✅ / ❌ if something seems off.
