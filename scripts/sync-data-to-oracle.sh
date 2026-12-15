#!/usr/bin/env bash
# sync-data-to-oracle.sh - two-tier lakehouse sync with WAL-safe state seeding.
set -euo pipefail

[[ -n "${FLEET_ENV:-}" && -f "${FLEET_ENV}" ]] && source "${FLEET_ENV}"

SSH_KEY="${SSH_KEY:-$HOME/.ssh/oracle_coolify_ed25519}"
LAKEHOUSE_DIR="${LOCAL_LAKEHOUSE_DIR:-$HOME/lakehouse}"
DATA_ROOT="${DATA_ROOT:-/data}"

DRY_RUN=0
FORCE_STATE=0
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --force-state) FORCE_STATE=1; shift ;;
    *) echo "error: unknown flag '$1'." >&2; exit 1 ;;
  esac
done

PUBLIC_IP="${1:-}"
REMOTE_USER="${2:-${SSH_USER:-ubuntu}}"
if [[ -z "$PUBLIC_IP" ]] || ! [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Usage: sync-data-to-oracle.sh [--dry-run] [--force-state] <PUBLIC_IP> [user]" >&2
  exit 1
fi

[[ -d "$LAKEHOUSE_DIR/lake" ]] || { echo "error: missing $LAKEHOUSE_DIR/lake" >&2; exit 2; }

SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
printf -v RSYNC_SSH 'ssh -i %q -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10' "$SSH_KEY"
EXCLUDES=(--exclude='staging/***' --exclude='*.tmp' --exclude='*.tmp.*' --exclude='*.part' --exclude='*-wal' --exclude='*-shm' --exclude='.DS_Store')
RSYNC_FLAGS=(-av --human-readable "${EXCLUDES[@]}")
[[ "$DRY_RUN" == "1" ]] && RSYNC_FLAGS+=(-n)

ssh "${SSH_OPTS[@]}" "${REMOTE_USER}@${PUBLIC_IP}" "mkdir -p ${DATA_ROOT}/lake ${DATA_ROOT}/serving ${DATA_ROOT}/state"
rsync "${RSYNC_FLAGS[@]}" --delete -e "$RSYNC_SSH" "${LAKEHOUSE_DIR}/lake/" "${REMOTE_USER}@${PUBLIC_IP}:${DATA_ROOT}/lake/"
if [[ -d "${LAKEHOUSE_DIR}/serving" ]]; then
  rsync "${RSYNC_FLAGS[@]}" --delete -e "$RSYNC_SSH" "${LAKEHOUSE_DIR}/serving/" "${REMOTE_USER}@${PUBLIC_IP}:${DATA_ROOT}/serving/"
fi

if [[ -d "${LAKEHOUSE_DIR}/state" ]]; then
  SNAP_ROOT="$(mktemp -d)"
  trap 'rm -rf "$SNAP_ROOT"' EXIT
  while IFS= read -r -d '' db; do
    rel="${db#"${LAKEHOUSE_DIR}/state/"}"
    dst="${SNAP_ROOT}/${rel}"
    mkdir -p "$(dirname "$dst")"
    if [[ "$DRY_RUN" == "1" ]]; then
      cp "$db" "$dst"
    else
      sqlite3 "$db" ".timeout 15000" ".backup '${dst}'"
    fi
  done < <(find "${LAKEHOUSE_DIR}/state" -type f \( -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db' \) ! -name '*.tmp*' -print0)

  STATE_RSYNC_FLAGS=("${RSYNC_FLAGS[@]}")
  if [[ "$FORCE_STATE" != "1" ]]; then
    STATE_RSYNC_FLAGS+=(--ignore-existing)
  elif [[ "$DRY_RUN" != "1" ]]; then
    if [[ -n "${CONTAINER_NAME:-}" ]]; then
      active_wal="$(ssh "${SSH_OPTS[@]}" "${REMOTE_USER}@${PUBLIC_IP}" "docker top ${CONTAINER_NAME} 2>/dev/null | grep -E 'node|python|uvicorn' | wc -l" || echo 0)"
      if [[ "${active_wal:-0}" -gt 0 && "${ALLOW_LIVE_STATE_OVERWRITE:-0}" != "1" ]]; then
        echo "error: ${CONTAINER_NAME} appears active; stop container or set ALLOW_LIVE_STATE_OVERWRITE=1 before --force-state." >&2
        exit 3
      fi
    fi
    ssh "${SSH_OPTS[@]}" "${REMOTE_USER}@${PUBLIC_IP}" "find ${DATA_ROOT}/state -type f \( -name '*-wal' -o -name '*-shm' \) -delete"
  fi
  rsync "${STATE_RSYNC_FLAGS[@]}" -e "$RSYNC_SSH" "${SNAP_ROOT}/" "${REMOTE_USER}@${PUBLIC_IP}:${DATA_ROOT}/state/"
fi
echo "[sync] Complete."
