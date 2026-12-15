#!/usr/bin/env bash
# verify-oracle-cutover.sh - pre-DNS, local loopback, and post-DNS fleet cutover verifier.
set -euo pipefail

[[ -n "${FLEET_ENV:-}" && -f "${FLEET_ENV}" ]] && source "${FLEET_ENV}"

SSH_KEY="${SSH_KEY:-$HOME/.ssh/oracle_coolify_ed25519}"
HEALTH_CHECKS="${HEALTH_CHECKS:-app-one:8789:/api/health app-two:8799:/api/health}"
POST_DNS_DOMAINS="${POST_DNS_DOMAINS:-app-one.example.com app-two.example.com}"
DISK_GUARDRAIL_GB="${DISK_GUARDRAIL_GB:-100}"
DATA_ROOT="${DATA_ROOT:-/data}"
FAILS=0

pass() { printf '  [PASS] %s\n' "$*"; }
fail() { printf '  [FAIL] %s\n' "$*" >&2; FAILS=$((FAILS + 1)); }

check_local_endpoints() {
  read -r -a SPECS <<< "$HEALTH_CHECKS"
  for spec in "${SPECS[@]}"; do
    IFS=':' read -r name port path <<< "$spec"
    out="$(python3 - "$name" "$port" "$path" <<'PYEOF'
import json, sys, time, urllib.request
name, port, path = sys.argv[1], sys.argv[2], sys.argv[3]
t0 = time.monotonic()
try:
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=8) as r:
        code = r.status
        body = r.read().decode("utf-8", "replace")
    dt = time.monotonic() - t0
    data = json.loads(body) if body.strip().startswith("{") else {}
    degraded = str(data.get("status", "")).lower() == "degraded"
    leaked_home = "/Us" "ers/" in body
    if code == 200 and not degraded and not leaked_home:
        print(f"OK {dt:.3f}")
    else:
        print(f"BAD code={code} degraded={degraded} leaked_home={leaked_home}")
except Exception as exc:
    print(f"ERR {type(exc).__name__}:{exc}")
PYEOF
)"
    if [[ "$out" == OK* ]]; then
      pass "${name} (127.0.0.1:${port}${path}) -> HTTP 200 (${out#OK }s)"
    else
      fail "${name} (127.0.0.1:${port}${path}) -> ${out}"
    fi
  done
}

mode="${1:-}"
shift || true

case "$mode" in
  --local)
    check_local_endpoints
    ;;
  --pre-dns)
    IP="${1:-}"
    USER_NAME="${2:-${SSH_USER:-ubuntu}}"
    if [[ -z "$IP" ]] || ! [[ "$IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "Usage: verify-oracle-cutover.sh --pre-dns <PUBLIC_IP> [user]" >&2
      exit 1
    fi
    SSH_CMD=(ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "${USER_NAME}@${IP}")
    "${SSH_CMD[@]}" 'echo OK' 2>/dev/null | grep -q OK && pass "SSH OK" || { fail "SSH failed"; exit 2; }
    read -r -a SPECS <<< "$HEALTH_CHECKS"
    for spec in "${SPECS[@]}"; do
      IFS=':' read -r name port path <<< "$spec"
      out="$("${SSH_CMD[@]}" "curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:${port}${path}" 2>/dev/null || echo 000)"
      [[ "$out" == "200" ]] && pass "${name} -> 200" || fail "${name} -> ${out}"
    done
    disk_gb="$("${SSH_CMD[@]}" "df -BG ${DATA_ROOT} | awk 'NR==2 {gsub(\"G\",\"\",\$3); print \$3}'" 2>/dev/null || echo ERR)"
    if [[ "$disk_gb" =~ ^[0-9]+$ && "$disk_gb" -lt "$DISK_GUARDRAIL_GB" ]]; then
      pass "Disk ${disk_gb}G (< ${DISK_GUARDRAIL_GB}G)"
    else
      fail "Disk check: ${disk_gb}"
    fi
    ;;
  --post-dns)
    read -r -a DOMS <<< "$POST_DNS_DOMAINS"
    for dom in "${DOMS[@]}"; do
      code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "https://${dom}/api/health" 2>/dev/null || echo 000)"
      [[ "$code" == "200" ]] && pass "https://${dom}/api/health -> 200" || fail "https://${dom}/api/health -> ${code}"
    done
    ;;
  *)
    echo "Usage: verify-oracle-cutover.sh <--local | --pre-dns <IP> [user] | --post-dns>" >&2
    exit 1
    ;;
esac

if [[ "$FAILS" -gt 0 ]]; then
  echo "RESULT: ${FAILS} CHECK(S) FAILED." >&2
  exit 3
fi
echo "RESULT: ALL CHECKS PASSED (0 failures)."
