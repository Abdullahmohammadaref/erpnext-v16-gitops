#!/usr/bin/env bash
set -euo pipefail

SWAP_SIZE_GB="${SWAP_SIZE_GB:-4}"
SKIP_SSH_HARDEN="${SKIP_SSH_HARDEN:-false}"

echo "=== [1/8] Base packages, Fail2ban & unattended-upgrades ==="
sudo apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg jq git make ufw rclone python3 unzip \
  fail2ban unattended-upgrades util-linux openssl dnsutils

echo "=== [2/8] Set UTC timezone ==="
sudo timedatectl set-timezone UTC || true

echo "=== [3/8] Harden SSH (key-check gate prevents lockout!) ==="
if [ "$SKIP_SSH_HARDEN" = "true" ]; then
  echo "SKIP_SSH_HARDEN=true; leaving SSH config unchanged."
else
  AUTH_KEYS="${HOME}/.ssh/authorized_keys"
  if [ ! -s "$AUTH_KEYS" ]; then
    echo "ABORTING SSH hardening: $AUTH_KEYS is missing or empty!" >&2
    echo "Add your SSH public key first, or rerun with SKIP_SSH_HARDEN=true." >&2
    exit 1
  fi
  sudo tee /etc/ssh/sshd_config.d/99-hardening.conf >/dev/null <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 3
X11Forwarding no
EOF
  sudo sshd -t
  if systemctl is-active --quiet ssh; then
    sudo systemctl reload ssh
  elif systemctl is-active --quiet ssh.socket; then
    sudo systemctl restart ssh.socket
  fi
  echo "SSH hardened. VERIFY login in a SECOND terminal before closing this session!"
fi

echo "=== [4/8] Enable Fail2ban ==="
sudo systemctl enable --now fail2ban

echo "=== [5/8] Docker Engine + Compose v2 + global log rotation ==="
if ! command -v docker >/dev/null 2>&1; then
  sudo install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  sudo chmod a+r /etc/apt/keyrings/docker.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
    $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
    sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
  sudo apt-get update -y
  sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

if [ ! -f /etc/docker/daemon.json ]; then
  sudo tee /etc/docker/daemon.json >/dev/null <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "5"
  },
  "live-restore": true
}
EOF
  sudo systemctl restart docker
fi
sudo usermod -aG docker "$USER" || true

echo "=== [6/8] Swapfile (${SWAP_SIZE_GB}G OOM cushion) ==="
if [ "$(swapon --show --noheadings | wc -l)" -eq 0 ] && [ "$SWAP_SIZE_GB" -gt 0 ]; then
  sudo fallocate -l "${SWAP_SIZE_GB}G" /swapfile || sudo dd if=/dev/zero of=/swapfile bs=1M count="$((SWAP_SIZE_GB * 1024))" status=progress
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile
  sudo swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
fi

echo "=== [7/8] Firewall (UFW) + Docker port note ==="
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp comment 'SSH'
sudo ufw allow 80/tcp comment 'HTTP + ACME'
sudo ufw allow 443/tcp comment 'HTTPS'
sudo ufw --force enable
echo "Note: Docker bypasses UFW for published 0.0.0.0 ports. Never publish 3306/6379/8000/9000 publicly."

echo "=== [8/8] Directories ==="
sudo mkdir -p /opt/erpnext/secrets /var/log/erpnext
sudo chmod 700 /opt/erpnext/secrets
sudo chown -R "$USER:$USER" /opt/erpnext /var/log/erpnext

echo "Bootstrap complete! Log out/in for docker group, upload backup_pubkey.asc to /opt/erpnext/secrets/."
