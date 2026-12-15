#!/usr/bin/env bash
# backup-oracle-state.sh - WAL-safe online SQLite backup & PRAGMA quick_check verifier.
set -euo pipefail

[[ -n "${FLEET_ENV:-}" && -f "${FLEET_ENV}" ]] && source "${FLEET_ENV}"

STATE_ROOT="${STATE_ROOT:-/data/state}"
BACKUP_ROOT="${BACKUP_ROOT:-/data/backups/state}"
RETENTION_DAYS="${RETENTION_DAYS:-2}"
FLEET_APPS="${FLEET_APPS:-app-one app-two}"
read -r -a STACKS <<< "$FLEET_APPS"

STAMP="$(date -u +%Y-%m-%dT%H%M%SZ)"
STAGE_DIR="$(mktemp -d)"
chmod 755 "$STAGE_DIR"
trap 'rm -rf "$STAGE_DIR"' EXIT

log() { printf '[backup-state] %s\n' "$*"; }

if [[ ! -d "$STATE_ROOT" ]]; then
  echo "error: STATE_ROOT does not exist: $STATE_ROOT" >&2
  exit 1
fi
mkdir -p "$BACKUP_ROOT"

db_count=0
json_count=0

while IFS= read -r -d '' db; do
  rel="${db#"${STATE_ROOT}/"}"
  dst="${STAGE_DIR}/${rel}"
  mkdir -p "$(dirname "$dst")"
  db_uid="$(stat -c '%u' "$db" 2>/dev/null || stat -f '%u' "$db" 2>/dev/null || echo "")"
  db_user="$(getent passwd "$db_uid" 2>/dev/null | cut -d: -f1 || true)"
  if [[ "$(id -u)" -eq 0 && -n "$db_user" && "$db_uid" != "0" ]] && command -v runuser >/dev/null 2>&1; then
    chmod 755 "$(dirname "$dst")"
    chown "$db_uid" "$(dirname "$dst")"
    runuser -u "$db_user" -- sqlite3 "$db" ".timeout 15000" ".backup '${dst}'"
  else
    sqlite3 "$db" ".timeout 15000" ".backup '${dst}'"
  fi
  chk="$(sqlite3 "$dst" "PRAGMA quick_check;" | head -n 1)"
  if [[ "$chk" != "ok" ]]; then
    echo "error: quick_check failed for $rel ($chk)" >&2
    exit 2
  fi
  sqlite3 "$dst" "PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;" >/dev/null 2>&1 || true
  rm -f "${dst}-wal" "${dst}-shm"
  db_count=$((db_count + 1))
done < <(find "$STATE_ROOT" -type f \( -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db' \) ! -name '*.tmp*' -print0)

while IFS= read -r -d '' f; do
  rel="${f#"${STATE_ROOT}/"}"
  dst="${STAGE_DIR}/${rel}"
  mkdir -p "$(dirname "$dst")"
  cp "$f" "$dst"
  json_count=$((json_count + 1))
done < <(find "$STATE_ROOT" -type f ! -name '*.sqlite' ! -name '*.sqlite3' ! -name '*.db' ! -name '*-wal' ! -name '*-shm' ! -name '*.tmp*' ! -name '.DS_Store' -print0)

stack_summary=""
for stack in "${STACKS[@]}"; do
  s_dbs=0
  if [[ -d "${STAGE_DIR}/${stack}" ]]; then
    s_dbs="$(find "${STAGE_DIR}/${stack}" -type f \( -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db' \) | wc -l | tr -d '[:space:]')"
  fi
  stack_summary="${stack_summary}${stack}=${s_dbs} "
done

ARCHIVE="${BACKUP_ROOT}/fleet-state-${STAMP}.tar.gz"
tar -C "$STAGE_DIR" -czf "$ARCHIVE" .
chmod 600 "$ARCHIVE"

FINAL_FILE="$ARCHIVE"
if [[ -n "${AGE_RECIPIENT:-}" ]]; then
  if ! command -v age >/dev/null 2>&1; then
    echo "error: AGE_RECIPIENT set without 'age' CLI installed." >&2
    rm -f "$ARCHIVE"
    exit 3
  fi
  age -r "$AGE_RECIPIENT" -o "${ARCHIVE}.age" "$ARCHIVE"
  chmod 600 "${ARCHIVE}.age"
  rm -f "$ARCHIVE"
  FINAL_FILE="${ARCHIVE}.age"
fi

if command -v sha256sum >/dev/null 2>&1; then
  sha256sum "$FINAL_FILE" > "${FINAL_FILE}.sha256"
else
  shasum -a 256 "$FINAL_FILE" > "${FINAL_FILE}.sha256"
fi
chmod 600 "${FINAL_FILE}.sha256"

if [[ -n "${RCLONE_REMOTE:-}" ]] && command -v rclone >/dev/null 2>&1; then
  rclone copy "$FINAL_FILE" "${RCLONE_REMOTE}/oracle-state/"
  rclone copy "${FINAL_FILE}.sha256" "${RCLONE_REMOTE}/oracle-state/"
fi

find "$BACKUP_ROOT" -type f -name 'fleet-state-*' -mtime "+${RETENTION_DAYS}" -delete || true
log "OK: backed up ${db_count} SQLite DBs (${stack_summary% }) + ${json_count} state files -> ${FINAL_FILE}"
