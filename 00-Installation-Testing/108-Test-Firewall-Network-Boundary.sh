#!/usr/bin/env bash
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

log_pass() { echo -e "[PASS] $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
log_warn() { echo -e "[WARN] $1"; WARN_COUNT=$((WARN_COUNT + 1)); }
log_fail() { echo -e "[FAIL] $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
log_info() { echo -e "[INFO] $1"; }
fail_exit() { echo -e "[FAIL] $1"; exit 1; }

print_summary() {
  local title="$1"
  echo ""
  echo "================================================================================"
  echo " Summary: $title"
  echo " Passed: $PASS_COUNT | Warnings: $WARN_COUNT | Failed: $FAIL_COUNT"
  echo "================================================================================"
  if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
  fi
}

check_cluster() {
  if ! kubectl get nodes >/dev/null 2>&1; then
    fail_exit "Cannot connect to Kubernetes cluster via KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
  fi
}

echo "================================================================================"
echo " [108] Firewall, Network Boundary, Egress Isolation & TLS Security Audit"
echo " Scope: Host Firewall, Exposed Ports, Egress Exfiltration Block, TLS & Headers"
echo "================================================================================"

check_cluster

EGRESS_POD="egress-audit-$(date +%s)"
cleanup() {
  kubectl delete pod -n litellm "$EGRESS_POD" --grace-period=0 --force >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 1. Host-Level Firewall Audit (ufw / nftables / iptables)
echo ""
echo "=== 1. Host Firewall & Default Policy Audit ==="
if command -v ufw >/dev/null 2>&1; then
  UFW_STATE=$(ufw status 2>/dev/null | head -n 1 || echo "inactive")
  if echo "$UFW_STATE" | grep -qi "active"; then
    log_pass "Host Firewall (UFW) is active."
  else
    log_warn "Host Firewall (UFW) is inactive or requires sudo ($UFW_STATE)."
  fi
elif command -v nft >/dev/null 2>&1 && nft list ruleset >/dev/null 2>&1; then
  NFT_RULES=$(nft list ruleset 2>/dev/null | wc -l)
  log_pass "Host Firewall (nftables) active with $NFT_RULES ruleset lines."
elif command -v iptables >/dev/null 2>&1 && iptables -L INPUT -n >/dev/null 2>&1; then
  INPUT_POL=$(iptables -L INPUT -n 2>/dev/null | head -n 1)
  log_info "Host iptables INPUT chain: $INPUT_POL"
  log_pass "Host iptables ruleset accessible."
else
  log_warn "Host firewall inspection skipped (WSL2 environment or insufficient privileges)."
fi

# 2. Sensitive Host Listening Port Exposure Audit
echo ""
echo "=== 2. Sensitive Port Exposure Audit (k3s API, Kubelet, PostgreSQL, etcd) ==="
if command -v ss >/dev/null 2>&1; then
  EXPOSED=$(ss -tulnp 2>/dev/null | grep -E ":(5432|2379|2380|10250)\b" | grep -E "0\.0\.0\.0|\*:" || echo "")
  if [ -z "$EXPOSED" ]; then
    log_pass "No database/etcd/kubelet ports (5432/2379/2380/10250) bound to 0.0.0.0 on host."
  else
    log_warn "Sensitive ports listening on 0.0.0.0 (verify firewall restricts external access):\n$EXPOSED"
  fi

  NODEPORTS=$(kubectl get svc -A -o json | python3 -c '
import sys, json
d = json.load(sys.stdin)
nps = [s.get("metadata", {}).get("namespace", "") + "/" + s.get("metadata", {}).get("name", "") for s in d.get("items", []) if s.get("spec", {}).get("type") == "NodePort"]
print(", ".join(nps))
')
  if [ -z "$NODEPORTS" ]; then
    log_pass "Zero unauthorized Kubernetes NodePort services exposed."
  else
    log_warn "NodePort services detected (confirm intentional): $NODEPORTS"
  fi
else
  log_warn "'ss' command not available; skipping host socket audit."
fi

# 3. Kubernetes NetworkPolicy Coverage & Egress Exfiltration Audit
echo ""
echo "=== 3. NetworkPolicy Coverage & Egress Isolation Audit ==="
for ns in litellm open-webui llamacpp-rocm searxng crispasr comfyui hermes-agent; do
  NP_CNT=$(kubectl get networkpolicy -n "$ns" --no-headers 2>/dev/null | wc -l || echo "0")
  if [ "$NP_CNT" -ge 1 ]; then
    log_pass "Namespace '$ns' protected by $NP_CNT NetworkPolicy resource(s)."
  else
    log_fail "Namespace '$ns' has ZERO NetworkPolicies configured!"
  fi
done

# Check if any NetworkPolicy restricts Egress (prevents Reverse Shell / Data Exfiltration)
EGRESS_POLS=$(kubectl get networkpolicy -A -o json | python3 -c '
import sys, json
d = json.load(sys.stdin)
cnt = sum(1 for np in d.get("items",[]) if "Egress" in np.get("spec",{}).get("policyTypes",[]))
print(cnt)
')
if [ "${EGRESS_POLS:-0}" -ge 1 ]; then
  log_pass "Egress Zero-Trust Policy: $EGRESS_POLS NetworkPolicy(s) enforce Egress restrictions."
else
  log_warn "No Egress NetworkPolicies detected; compromised pods may be able to initiate outbound reverse shells."
fi

# 4. Public TLS Version, Certificate Expiry & HTTP Security Headers Audit
echo ""
echo "=== 4. Public TLS Cipher, Cert Expiry & HTTP Security Headers ==="
for domain in "chat.kung.nyc" "api.kung.nyc"; do
  # Check TLS certificate expiry
  EXPIRY_DAYS=$(python3 - "$domain" <<'PYEOF'
import sys, ssl, socket, datetime
host = sys.argv[1]
try:
    ctx = ssl.create_default_context()
    with socket.create_connection((host, 443), timeout=8) as sock:
        with ctx.wrap_socket(sock, server_hostname=host) as ssock:
            cert = ssock.getpeercert()
            tls_ver = ssock.version()
            not_after = datetime.datetime.strptime(cert["notAfter"], "%b %d %H:%M:%S %Y %Z").replace(tzinfo=datetime.timezone.utc)
            days = (not_after - datetime.datetime.now(datetime.timezone.utc)).days
            print(f"{days}|{tls_ver}")
except Exception as e:
    print(f"ERR|{e}")
PYEOF
)
  if [[ "$EXPIRY_DAYS" != ERR* ]]; then
    DAYS="${EXPIRY_DAYS%%|*}"
    TVER="${EXPIRY_DAYS#*|}"
    if [ "$DAYS" -ge 14 ]; then
      log_pass "TLS ($domain): $TVER active, cert valid for $DAYS days."
    else
      log_fail "TLS ($domain): Certificate expires in $DAYS days (< 14 day threshold)!"
    fi
  else
    log_warn "TLS ($domain) probe failed: ${EXPIRY_DAYS#ERR|}"
  fi

  # Check HTTP Security Headers
  HEADERS=$(curl -sI --max-time 8 "https://${domain}" 2>/dev/null || echo "")
  MISSING=""
  for h in "strict-transport-security" "x-content-type-options"; do
    echo "$HEADERS" | grep -qi "^${h}:" || MISSING="${MISSING} ${h}"
  done
  if [ -z "$MISSING" ]; then
    log_pass "HTTP Security Headers ($domain): HSTS & X-Content-Type-Options present."
  else
    log_warn "HTTP Security Headers ($domain) missing:${MISSING} (configure in Cloudflare Transform Rules or Ingress)."
  fi
done

print_summary "[108] Firewall, Network Boundary & TLS Audit"