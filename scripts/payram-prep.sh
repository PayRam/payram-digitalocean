#!/usr/bin/env bash
set -euo pipefail

echo "[payram-build] Configuring UFW firewall..."
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp
ufw allow 80/tcp
# payram-updater runs on the droplet and listens on Docker's bridge; without
# this rule the PayRam container cannot reach it and the Update button fails.
ufw allow in on docker0 to any port 2567 proto tcp
ufw --force enable

echo "[payram-build] Saving the PayRam installer (first boot downloads the newest)..."
curl -fsSL --retry 3 https://payram.com/setup_payram.sh -o /opt/payram/setup_payram.sh
# First boot has nobody to answer questions, so an installer that asks them
# would leave every new droplet without PayRam.
grep -q -- '--unattended)' /opt/payram/setup_payram.sh || {
  echo "[payram-build] The released installer cannot install without questions yet. Release payram-scripts first." >&2
  exit 1
}

chmod +x /opt/payram/welcome.sh /etc/update-motd.d/99-image-readme \
  /var/lib/cloud/scripts/per-instance/001-payram-first-boot.sh

echo "[payram-build] Wiring first-login welcome banner into root .bashrc..."
grep -qxF '/opt/payram/welcome.sh' /root/.bashrc 2>/dev/null || echo '/opt/payram/welcome.sh' >> /root/.bashrc

echo "[payram-build] Downloading the PayRam image, so first boot fetches only what changed since..."
docker pull payramapp/payram:latest || echo "[payram-build] Download failed; first boot will do it."

echo "[payram-build] Done."
