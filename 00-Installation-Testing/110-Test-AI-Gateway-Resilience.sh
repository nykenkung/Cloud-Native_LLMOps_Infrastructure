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
echo " [110] AI Gateway Resilience, Anti-DoS (Sponge Attack) & Rate-Limit Audit"
echo " Scope: Oversized Payload Guard, Extreme max_tokens Guard, Malformed JSON, Burst"
echo "================================================================================"

check_cluster

export LITELLM_API_KEY="${LITELLM_API_KEY:-$(kubectl get secret -n litellm my-litellm-postgres-config -o jsonpath='{.data.master-key}' 2>/dev/null | base64 -d 2>/dev/null || echo '')}"
LITELLM_IP=$(kubectl get svc -n litellm litellm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || kubectl get svc -n litellm litellm -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")

if [ -z "$LITELLM_IP" ]; then
  fail_exit "LiteLLM service IP not found."
fi

# 1. Malformed & Deeply Nested JSON Fuzzing Defense
echo ""
echo "=== 1. Malformed JSON & Invalid Schema Fuzzing ==="
BAD_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
  -H "Authorization: Bearer ${LITELLM_API_KEY}" -H "Content-Type: application/json" \
  -d '{"model": "default", "messages": "NOT_A_LIST", "temperature": "HOT"}' \
  "http://${LITELLM_IP}:4000/v1/chat/completions" 2>/dev/null || echo "000")

if [[ "$BAD_CODE" =~ ^(400|422)$ ]]; then
  log_pass "Malformed Schema Rejected Cleanly: HTTP $BAD_CODE (No backend crash)."
else
  log_fail "Malformed Schema returned unexpected HTTP $BAD_CODE (expected 400/422)."
fi

# 2. Sponge Attack Defense: Extreme max_tokens Parameter
echo ""
echo "=== 2. Sponge Attack Defense (Extreme max_tokens=9999999) ==="
SPONGE_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 \
  -H "Authorization: Bearer ${LITELLM_API_KEY}" -H "Content-Type: application/json" \
  -d '{"model": "default", "messages": [{"role": "user", "content": "hi"}], "max_tokens": 9999999}' \
  "http://${LITELLM_IP}:4000/v1/chat/completions" 2>/dev/null || echo "000")

if [[ "$SPONGE_CODE" =~ ^(400|413|422)$ ]]; then
  log_pass "Extreme max_tokens Blocked at Gateway: HTTP $SPONGE_CODE."
else
  log_warn "Extreme max_tokens returned HTTP $SPONGE_CODE (recommend configuring max_tokens cap in LiteLLM config)."
fi

# 3. Oversized HTTP Payload Defense (Anti-OOM DoS via 12MB JSON Body)
echo ""
echo "=== 3. Oversized Payload Defense (12MB Request Body) ==="
BIG_CODE=$(python3 - "$LITELLM_IP" <<'PYEOF'
import sys, os, urllib.request, urllib.error
url = f"http://{sys.argv[1]}:4000/v1/chat/completions"
body = (b'{"model":"default","messages":[{"role":"user","content":"' + b'A' * (12 * 1024 * 1024) + b'"}]}')
req = urllib.request.Request(url, data=body, headers={
    "Authorization": f"Bearer {os.environ.get('LITELLM_API_KEY','')}",
    "Content-Type": "application/json"
})
try:
    with urllib.request.urlopen(req, timeout=15) as r:
        print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception:
    print("CONN_RESET")
PYEOF
)

if [[ "$BIG_CODE" =~ ^(400|413|422|CONN_RESET)$ ]]; then
  log_pass "Oversized 12MB Payload Defended: $BIG_CODE (UMA VRAM protected)."
else
  log_warn "Oversized 12MB Payload returned $BIG_CODE (verify Ingress proxy-body-size / LiteLLM request limits)."
fi

# 4. Gateway Rate-Limiting / Burst Protection Probe
echo ""
echo "=== 4. Gateway Rate-Limiting Burst Probe (30 rapid /v1/models calls) ==="
RL_RES=$(python3 - "$LITELLM_IP" <<'PYEOF'
import sys, os, urllib.request, urllib.error, concurrent.futures
url = f"http://{sys.argv[1]}:4000/v1/models"
headers = {"Authorization": f"Bearer {os.environ.get('LITELLM_API_KEY','')}"}
codes = []
def hit():
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=5) as r:
            codes.append(r.status)
    except urllib.error.HTTPError as e:
        codes.append(e.code)
    except Exception:
        codes.append(0)
with concurrent.futures.ThreadPoolExecutor(max_workers=15) as ex:
    concurrent.futures.wait([ex.submit(hit) for _ in range(30)])
c429 = codes.count(429)
c5xx = sum(1 for c in codes if 500 <= c < 600)
print(f"{c429}|{c5xx}|{len(codes)}")
PYEOF
)
C429=$(echo "$RL_RES" | cut -d'|' -f1)
C5XX=$(echo "$RL_RES" | cut -d'|' -f2)

if [ "${C5XX:-0}" -gt 0 ]; then
  log_fail "Gateway Burst Probe caused $C5XX server 5xx error(s)."
elif [ "${C429:-0}" -gt 0 ]; then
  log_pass "Gateway Rate-Limiting Active: $C429/30 burst requests throttled with HTTP 429."
else
  log_warn "Gateway handled 30 burst requests with 0 errors, but no HTTP 429 triggered (verify RPM rate-limit policies for non-master Virtual Keys)."
fi

print_summary "[110] AI Gateway Resilience & Anti-DoS Audit"
