#!/usr/bin/env bash
# verify-oracle-cutover.sh - pre-DNS, local loopback, and post-DNS fleet cutover verifier.
set -euo pipefail

[[ -n "${FLEET_ENV:-}" && -f "${FLEET_ENV}" ]] && source "${FLEET_ENV}"

SSH_KEY="${SSH_KEY:-$HOME/.ssh/oracle_coolify_ed25519}"
HEALTH_CHECKS="${HEALTH_CHECKS:-app-one:8789:/api/health app-two:8799:/api/health}"
WEBHOOK_CHECKS="${WEBHOOK_CHECKS:-}"
COOKIE_FREE_PATHS="${COOKIE_FREE_PATHS:-}"
POST_DNS_DOMAINS="${POST_DNS_DOMAINS:-app-one.example.com app-two.example.com}"
DISK_GUARDRAIL_GB="${DISK_GUARDRAIL_GB:-100}"
MIN_FREE_RAM_MB="${MIN_FREE_RAM_MB:-512}"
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
        has_cookie = bool(r.headers.get("Set-Cookie"))
    dt = time.monotonic() - t0
    data = json.loads(body) if body.strip().startswith("{") else {}
    degraded = str(data.get("status", "")).lower() == "degraded"
    leaked_home = "/Us" "ers/" in body
    if code == 200 and not degraded and not leaked_home and not has_cookie:
        print(f"OK {dt:.3f}")
    else:
        print(f"BAD code={code} degraded={degraded} leaked_home={leaked_home} set_cookie={has_cookie}")
except Exception as exc:
    print(f"ERR {type(exc).__name__}:{exc}")
PYEOF
)"
    if [[ "$out" == OK* ]]; then
      pass "${name} (127.0.0.1:${port}${path}) -> HTTP 200 zero-cookie (${out#OK }s)"
    else
      fail "${name} (127.0.0.1:${port}${path}) -> ${out}"
    fi
  done

  if [[ -n "$COOKIE_FREE_PATHS" ]]; then
    read -r -a CSPECS <<< "$COOKIE_FREE_PATHS"
    for cspec in "${CSPECS[@]}"; do
      IFS=':' read -r name port cpath <<< "$cspec"
      ck_out="$(python3 - "$port" "$cpath" <<'PYEOF'
import sys, urllib.request
port, path = sys.argv[1], sys.argv[2]
try:
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=6) as r:
        print("OK" if not r.headers.get("Set-Cookie") else "COOKIE_LEAK")
except Exception as exc:
    print(f"ERR:{type(exc).__name__}")
PYEOF
)"
      [[ "$ck_out" == "OK" ]] && pass "${name} zero-cookie (${cpath})" || fail "${name} zero-cookie (${cpath}) -> ${ck_out}"
    done
  fi

  if [[ -n "$WEBHOOK_CHECKS" ]]; then
    read -r -a WSPECS <<< "$WEBHOOK_CHECKS"
    for wspec in "${WSPECS[@]}"; do
      IFS=':' read -r name port wpath <<< "$wspec"
      code="$(python3 - "$port" "$wpath" <<'PYEOF'
import sys, urllib.error, urllib.request
port, path = sys.argv[1], sys.argv[2]
req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=b"{}", method="POST", headers={"Content-Type": "application/json"})
try:
    with urllib.request.urlopen(req, timeout=6) as r:
        print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception:
    print(0)
PYEOF
)"
      if [[ "$code" == "400" || "$code" == "401" || "$code" == "403" ]]; then
        pass "${name} webhook unsigned POST rejected (${code})"
      else
        fail "${name} webhook unsigned POST unexpected status (${code})"
      fi
    done
  fi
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
    avail_mb="$("${SSH_CMD[@]}" "awk '/MemAvailable:/ {printf \"%d\", \$2/1024}' /proc/meminfo" 2>/dev/null || echo ERR)"
    if [[ "$avail_mb" =~ ^[0-9]+$ && "$avail_mb" -ge "$MIN_FREE_RAM_MB" ]]; then
      pass "Available RAM ${avail_mb} MiB (>= ${MIN_FREE_RAM_MB} MiB)"
    else
      fail "Available RAM check: ${avail_mb} MiB"
    fi
    if [[ -n "${CONTAINER_UID_CHECK:-}" ]]; then
      uid="$("${SSH_CMD[@]}" "docker exec ${CONTAINER_UID_CHECK} id -u" 2>/dev/null || echo ERR)"
      [[ "$uid" == "1000" ]] && pass "Container ${CONTAINER_UID_CHECK} UID=1000" || fail "Container ${CONTAINER_UID_CHECK} UID=${uid} (expected 1000)"
    fi
    ;;
  --post-dns)
    read -r -a DOMS <<< "$POST_DNS_DOMAINS"
    for dom in "${DOMS[@]}"; do
      hdrs="$(curl -sS -D - -o /dev/null --max-time 10 "https://${dom}/api/health" 2>/dev/null || true)"
      code="$(printf '%s' "$hdrs" | awk 'NR==1 {print $2}')"
      has_cookie="$(printf '%s' "$hdrs" | grep -iq '^set-cookie:' && echo 1 || echo 0)"
      [[ "$code" == "200" && "$has_cookie" == "0" ]] && pass "https://${dom}/api/health -> 200 zero-cookie" || fail "https://${dom}/api/health -> code=${code:-000} cookie=${has_cookie}"
      if [[ "${CHECK_MX:-0}" == "1" ]] && command -v dig >/dev/null 2>&1; then
        mx="$(dig +short MX "$dom" | head -n 1 || true)"
        [[ -n "$mx" ]] && pass "MX ${dom} -> ${mx}" || fail "MX missing for ${dom}"
      fi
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
