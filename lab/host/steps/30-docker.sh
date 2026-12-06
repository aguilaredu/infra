#!/bin/sh
# Docker drops forwarded traffic by default, which cuts lab-gw (on incusbr0) off the
# internet. Docker's own setting "ip-forward-no-drop" stops that. Skipped if Docker
# isn't installed. Connectivity only, not security: the lab's containment doesn't
# depend on it (the host never sees labnet traffic).
set -e
command -v docker >/dev/null || exit 0
CONF=/etc/docker/daemon.json

sudo apt-get install -y jq
[ -f "$CONF" ] || echo '{}' | sudo tee "$CONF" >/dev/null
[ "$(sudo jq -r '."ip-forward-no-drop" // false' "$CONF")" = true ] && exit 0

sudo cp "$CONF" "$CONF.bak"
sudo jq '."ip-forward-no-drop" = true' "$CONF.bak" | sudo tee "$CONF" >/dev/null
if ! sudo systemctl restart docker; then
  sudo cp "$CONF.bak" "$CONF"
  sudo systemctl restart docker
  echo "This Docker version doesn't support ip-forward-no-drop; restored the old config."
  echo "Options: update Docker, or remove it from this machine."
  exit 1
fi

# Docker already set DROP before this setting existed; undo it once (no reboot needed)
sudo iptables -P FORWARD ACCEPT
