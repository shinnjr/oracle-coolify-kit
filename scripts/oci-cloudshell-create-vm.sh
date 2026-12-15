#!/usr/bin/env bash
# oci-cloudshell-create-vm.sh - run inside Oracle Cloud Shell.
# Provisions an Always Free VM.Standard.A1.Flex (4 OCPU / 24 GB RAM / 200 GB boot volume),
# Ubuntu 24.04 ARM64 instance with VCN ingress limited to TCP 22, 80, 443.
set -euo pipefail

[[ -n "${FLEET_ENV:-}" && -f "${FLEET_ENV}" ]] && source "${FLEET_ENV}"

COMP="${OCI_TENANCY:-${OCI_CLI_TENANCY_ID:-}}"
if [[ -z "$COMP" ]]; then
  echo "ERROR: Run this inside Oracle Cloud Shell (OCI_TENANCY not set)." >&2
  exit 1
fi

OCPUS="${OCPUS:-4}"
MEM_GB="${MEM_GB:-24}"
BOOT_GB="${BOOT_GB:-200}"
NAME="${OCI_INSTANCE_NAME:-coolify-hub}"
PUBKEY="${ORACLE_SSH_PUBKEY:-}"
PUBKEY_FILE="${ORACLE_SSH_PUBKEY_FILE:-$HOME/.ssh/oracle_coolify_ed25519.pub}"

if [[ -z "$PUBKEY" && -r "$PUBKEY_FILE" ]]; then
  PUBKEY="$(tr -d '\r\n' < "$PUBKEY_FILE")"
fi
if [[ -z "$PUBKEY" ]]; then
  echo "ERROR: Set ORACLE_SSH_PUBKEY or ORACLE_SSH_PUBKEY_FILE to your SSH public key." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
printf '%s\n' "$PUBKEY" > "${TMP_DIR}/oracle.pub"
echo "[1/5] Tenancy: $COMP | Region: ${OCI_REGION:-default} | Shape: VM.Standard.A1.Flex (${OCPUS} OCPU / ${MEM_GB} GB / ${BOOT_GB} GB)"

EXISTING_ID=$(oci compute instance list --compartment-id "$COMP" --display-name "$NAME" \
  --query "data[?\"lifecycle-state\"=='RUNNING' || \"lifecycle-state\"=='PROVISIONING'] | [0].id" \
  --raw-output 2>/dev/null || true)

SUBNET_ID=$(oci network subnet list --compartment-id "$COMP" \
  --query "data[?\"lifecycle-state\"=='AVAILABLE' && !\"prohibit-public-ip-on-vnic\"] | [0].id" \
  --raw-output 2>/dev/null || true)

if [[ -z "$SUBNET_ID" || "$SUBNET_ID" == "null" ]]; then
  echo "[2/5] Creating VCN, Internet Gateway, Route Table, and Public Subnet..."
  VCN_JSON=$(oci network vcn create --compartment-id "$COMP" --cidr-block "10.0.0.0/16" \
    --display-name "${NAME}-vcn" --dns-label "coolifyhub" --wait-for-state AVAILABLE)
  VCN_ID=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["id"])' <<< "$VCN_JSON")
  RT_ID=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["default-route-table-id"])' <<< "$VCN_JSON")
  IGW_ID=$(oci network internet-gateway create --compartment-id "$COMP" --vcn-id "$VCN_ID" \
    --is-enabled true --display-name "${NAME}-igw" --wait-for-state AVAILABLE \
    --query "data.id" --raw-output)
  oci network route-table update --rt-id "$RT_ID" --force \
    --route-rules "[{\"cidrBlock\":\"0.0.0.0/0\",\"networkEntityId\":\"${IGW_ID}\"}]" >/dev/null
  SUBNET_ID=$(oci network subnet create --compartment-id "$COMP" --vcn-id "$VCN_ID" \
    --cidr-block "10.0.0.0/24" --display-name "${NAME}-public" --dns-label "pub" \
    --route-table-id "$RT_ID" --prohibit-public-ip-on-vnic false --wait-for-state AVAILABLE \
    --query "data.id" --raw-output)
else
  echo "[2/5] Reusing existing public subnet: $SUBNET_ID"
fi

SECLIST_ID=$(oci network subnet get --subnet-id "$SUBNET_ID" --query "data.\"security-list-ids\"[0]" --raw-output)
echo "[3/5] Opening VCN TCP ports 22, 80, 443 on Security List $SECLIST_ID (port 8000 stays private)..."
oci network security-list get --security-list-id "$SECLIST_ID" > "${TMP_DIR}/seclist.json"
python3 - "${TMP_DIR}/seclist.json" "${TMP_DIR}/ingress.json" <<'PYEOF'
import json, sys
raw = json.load(open(sys.argv[1]))["data"]["ingress-security-rules"]
def norm(r):
    out = {
        "source": r["source"],
        "sourceType": r.get("source-type", "CIDR_BLOCK"),
        "protocol": str(r["protocol"]),
        "isStateless": bool(r.get("is-stateless", False)),
    }
    if r.get("description"): out["description"] = r["description"]
    if r.get("tcp-options"):
        tp = r["tcp-options"]
        to = {}
        if tp.get("destination-port-range"): to["destinationPortRange"] = tp["destination-port-range"]
        if tp.get("source-port-range"): to["sourcePortRange"] = tp["source-port-range"]
        if to: out["tcpOptions"] = to
    if r.get("udp-options"):
        up = r["udp-options"]
        uo = {}
        if up.get("destination-port-range"): uo["destinationPortRange"] = up["destination-port-range"]
        if up.get("source-port-range"): uo["sourcePortRange"] = up["source-port-range"]
        if uo: out["udpOptions"] = uo
    if r.get("icmp-options"): out["icmpOptions"] = r["icmp-options"]
    return out
rules = [norm(r) for r in raw]
existing = {
    int(r["tcpOptions"]["destinationPortRange"]["min"])
    for r in rules
    if r["protocol"] == "6" and r["source"] == "0.0.0.0/0"
    and (r.get("tcpOptions", {}).get("destinationPortRange") or {}).get("min") == (r.get("tcpOptions", {}).get("destinationPortRange") or {}).get("max")
    and (r.get("tcpOptions", {}).get("destinationPortRange") or {}).get("min") is not None
}
for port, desc in [(22, "SSH"), (80, "HTTP"), (443, "HTTPS")]:
    if port not in existing:
        rules.append({
            "source": "0.0.0.0/0", "sourceType": "CIDR_BLOCK", "protocol": "6",
            "isStateless": False, "tcpOptions": {"destinationPortRange": {"min": port, "max": port}},
            "description": desc,
        })
json.dump(rules, open(sys.argv[2], "w"))
PYEOF
oci network security-list update --security-list-id "$SECLIST_ID" \
  --ingress-security-rules "file://${TMP_DIR}/ingress.json" --force >/dev/null

if [[ -n "$EXISTING_ID" && "$EXISTING_ID" != "null" ]]; then
  echo "[4/5] Reusing existing instance: $EXISTING_ID..."
  INST_ID="$EXISTING_ID"
else
  IMAGE_ID=$(oci compute image list --compartment-id "$COMP" \
    --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
    --shape "VM.Standard.A1.Flex" --sort-by TIMECREATED --sort-order DESC \
    --query "data[0].id" --raw-output)
  ADS=$(oci iam availability-domain list --compartment-id "$COMP" \
    --query "data[*].name" --raw-output | python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)))')
  INST_ID=""
  while IFS= read -r AD; do
    [[ -z "$AD" ]] && continue
    echo "    Trying Availability Domain: $AD ..."
    if oci compute instance launch \
      --availability-domain "$AD" --compartment-id "$COMP" --shape "VM.Standard.A1.Flex" \
      --shape-config "{\"ocpus\": ${OCPUS}, \"memoryInGBs\": ${MEM_GB}}" \
      --image-id "$IMAGE_ID" --subnet-id "$SUBNET_ID" --boot-volume-size-in-gbs "$BOOT_GB" \
      --display-name "$NAME" --ssh-authorized-keys-file "${TMP_DIR}/oracle.pub" \
      --assign-public-ip true --wait-for-state RUNNING \
      --query "data.id" --raw-output >"${TMP_DIR}/launch.out" 2>"${TMP_DIR}/launch.err"; then
      INST_ID=$(tr -d '[:space:]' < "${TMP_DIR}/launch.out")
      break
    else
      cat "${TMP_DIR}/launch.err" >&2
    fi
  done <<< "$ADS"
  [[ -z "$INST_ID" ]] && { echo "ERROR: Could not launch VM in any AD." >&2; exit 2; }
fi

PUBLIC_IP=$(oci compute instance list-vnics --instance-id "$INST_ID" --query "data[0].\"public-ip\"" --raw-output)
echo "PUBLIC_IP=${PUBLIC_IP} INSTANCE_ID=${INST_ID} SSH_USER=ubuntu"
