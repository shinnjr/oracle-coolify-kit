#!/usr/bin/env bash
# oracle-bootstrap.sh - idempotent Ubuntu 24.04 ARM64 + Coolify host setup.
set -euo pipefail

[[ -n "${FLEET_ENV:-}" && -f "${FLEET_ENV}" ]] && source "${FLEET_ENV}"

SSH_KEY="${SSH_KEY:-$HOME/.ssh/oracle_coolify_ed25519}"
COOLIFY_INSTALL_URL="https://cdn.coollabs.io/coolify/install.sh"
DATA_ROOT="${DATA_ROOT:-/data}"
FLEET_APPS="${FLEET_APPS:-app-one app-two}"
ALLOWED_PORTS=(22 80 443)

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
  shift
fi

usage() {
  cat >&2 <<'EOF'
Usage: scripts/oracle-bootstrap.sh [--dry-run] <PUBLIC_IP> [user]
EOF
}

PUBLIC_IP="${1:-}"
REMOTE_USER="${2:-${SSH_USER:-ubuntu}}"

if [[ -z "$PUBLIC_IP" ]] || ! [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  usage
  exit 1
fi

SSH_BASE=(ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "${REMOTE_USER}@${PUBLIC_IP}")
log() { printf '[bootstrap] %s\n' "$*"; }
dry() { printf '[dry-run] %s\n' "$*"; }

run_remote() {
  local cmd="$1"
  if [[ "$DRY_RUN" == "1" ]]; then
    dry "ssh ${REMOTE_USER}@${PUBLIC_IP} '${cmd}'"
  else
    "${SSH_BASE[@]}" "$cmd"
  fi
}

read -r -a APP_LIST <<< "$FLEET_APPS"
mkdir_targets=("${DATA_ROOT}/lake" "${DATA_ROOT}/backups/state")
for app in "${APP_LIST[@]}"; do
  mkdir_targets+=("${DATA_ROOT}/serving/${app}" "${DATA_ROOT}/state/${app}")
done

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY RUN: no SSH connections opened."
  dry "ssh ${REMOTE_USER}@${PUBLIC_IP} 'sudo apt-get update && sudo apt-get upgrade -y'"
  dry "ssh ${REMOTE_USER}@${PUBLIC_IP} 'sudo ufw allow 22,80,443/tcp && sudo ufw --force enable'"
  dry "ssh ${REMOTE_USER}@${PUBLIC_IP} 'sudo mkdir -p ${mkdir_targets[*]} && sudo chown -R 1000:1000 ${DATA_ROOT}'"
  dry "ssh ${REMOTE_USER}@${PUBLIC_IP} 'curl -fsSL ${COOLIFY_INSTALL_URL} | sudo bash' (skip if coolify running)"
  exit 0
fi

if [[ ! -r "$SSH_KEY" ]]; then
  echo "error: SSH key not readable: $SSH_KEY" >&2
  exit 2
fi

if ! "${SSH_BASE[@]}" 'echo SSH_OK' 2>&1 | grep -q SSH_OK; then
  echo "error: SSH connectivity check failed for ${REMOTE_USER}@${PUBLIC_IP}." >&2
  exit 2
fi

run_remote 'sudo apt-get update && sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade -y && sudo apt-get autoremove -y'
run_remote 'sudo apt-get install -y ufw sqlite3'
run_remote 'sudo ufw --force reset && sudo ufw default deny incoming && sudo ufw default allow outgoing'
for port in "${ALLOWED_PORTS[@]}"; do
  run_remote "sudo ufw allow ${port}/tcp"
done
run_remote 'sudo ufw --force enable'
run_remote 'for port in 80 443; do sudo iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || sudo iptables -I INPUT 1 -p tcp --dport "$port" -j ACCEPT; done'
run_remote '
if ! swapon --show | grep -q /swapfile; then
  sudo fallocate -l 4G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile
  grep -q "/swapfile" /etc/fstab || echo "/swapfile none swap sw 0 0" | sudo tee -a /etc/fstab >/dev/null
fi
sudo mkdir -p /etc/docker
if [ ! -f /etc/docker/daemon.json ]; then
  printf "{\"log-driver\":\"json-file\",\"log-opts\":{\"max-size\":\"10m\",\"max-file\":\"3\"}}\n" | sudo tee /etc/docker/daemon.json >/dev/null
fi'

dirs_joined="${mkdir_targets[*]}"
run_remote "sudo mkdir -p ${dirs_joined} && sudo chown -R 1000:1000 ${DATA_ROOT} && sudo chmod 750 ${DATA_ROOT}/backups/state"
run_remote 'if sudo docker ps -a --format "{{.Names}}" 2>/dev/null | grep -qi coolify; then echo "Coolify present"; else curl -fsSL '"${COOLIFY_INSTALL_URL}"' | sudo bash; fi'
run_remote "sudo usermod -aG docker ${REMOTE_USER} || true"
log "Bootstrap complete. Tunnel Coolify safely with: ssh -N -L 8000:127.0.0.1:8000 ${REMOTE_USER}@${PUBLIC_IP}"
