#!/usr/bin/env bash
# wire-oracle-coolify.sh - SSH host alias, Coolify MCP wiring, sync, and cutover wrapper.
set -euo pipefail

[[ -n "${FLEET_ENV:-}" && -f "${FLEET_ENV}" ]] && source "${FLEET_ENV}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SSH_ALIAS="${SSH_ALIAS:-oracle}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/oracle_coolify_ed25519}"
SSH_CONFIG="${SSH_CONFIG_PATH:-$HOME/.ssh/config}"
MCP_CONFIG="${MCP_CONFIG_PATH:-$HOME/.config/mcp_config.json}"

usage() {
  cat >&2 <<'EOF'
Usage:
  wire-oracle-coolify.sh ssh <PUBLIC_IP> [user]
  wire-oracle-coolify.sh mcp <COOLIFY_BASE_URL> <COOLIFY_API_TOKEN>
  wire-oracle-coolify.sh sync [--dry-run] [--force-state] <PUBLIC_IP> [user]
  wire-oracle-coolify.sh verify <--pre-dns <PUBLIC_IP> [user] | --local | --post-dns>
EOF
}

cmd="${1:-}"
shift || true

case "$cmd" in
  ssh)
    IP="${1:-}"
    USER_NAME="${2:-${SSH_USER:-ubuntu}}"
    if [[ -z "$IP" ]] || ! [[ "$IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "error: provide a valid IPv4 address." >&2
      usage
      exit 1
    fi
    mkdir -p "$(dirname "$SSH_CONFIG")"
    chmod 700 "$(dirname "$SSH_CONFIG")"
    touch "$SSH_CONFIG"
    chmod 600 "$SSH_CONFIG"
    python3 - "$SSH_CONFIG" "$SSH_ALIAS" "$IP" "$USER_NAME" "$SSH_KEY" <<'PYEOF'
import pathlib, re, sys
cfg_path, alias, ip, user, key = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
text = cfg_path.read_text(encoding="utf-8") if cfg_path.exists() else ""
block = (
    "# BEGIN ORACLE COOLIFY\n"
    f"Host {alias}\n"
    f"  HostName {ip}\n"
    f"  User {user}\n"
    f"  IdentityFile {key}\n"
    "  IdentitiesOnly yes\n"
    "  ServerAliveInterval 60\n"
    "  StrictHostKeyChecking accept-new\n"
    "# END ORACLE COOLIFY\n"
)
pattern = re.compile(r"# BEGIN ORACLE COOLIFY.*?# END ORACLE COOLIFY\n?", re.S)
text = pattern.sub(block, text) if pattern.search(text) else (text.rstrip("\n") + ("\n\n" if text.strip() else "") + block)
cfg_path.write_text(text, encoding="utf-8")
PYEOF
    bash "$SCRIPT_DIR/oracle-bootstrap.sh" "$IP" "$USER_NAME"
    ;;
  mcp)
    BASE_URL="${1:-}"
    TOKEN="${2:-}"
    if [[ -z "$BASE_URL" || -z "$TOKEN" ]]; then
      usage
      exit 1
    fi
    BASE_URL="${BASE_URL%/}"
    mkdir -p "$(dirname "$MCP_CONFIG")"
    python3 - "$MCP_CONFIG" "$BASE_URL" "$TOKEN" <<'PYEOF'
import json, pathlib, sys
path, url, token = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
data = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
data.setdefault("mcpServers", {})["coolify"] = {
    "command": "npx",
    "args": ["-y", "@masonator/coolify-mcp"],
    "env": {"COOLIFY_BASE_URL": url, "COOLIFY_ACCESS_TOKEN": token},
}
path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
path.chmod(0o600)
PYEOF
    COOLIFY_BASE_URL="$BASE_URL" COOLIFY_ACCESS_TOKEN="$TOKEN" npx -y @masonator/coolify-mcp doctor < /dev/null
    ;;
  sync)
    exec bash "$SCRIPT_DIR/sync-data-to-oracle.sh" "$@"
    ;;
  verify)
    exec bash "$SCRIPT_DIR/verify-oracle-cutover.sh" "$@"
    ;;
  *)
    usage
    exit 1
    ;;
esac
