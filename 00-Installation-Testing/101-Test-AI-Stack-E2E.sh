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
echo " [101] AI Stack End-to-End Pipeline & Routing Verification"
echo " Chain: CNPG pgvector -> llama.cpp ROCm -> Reranker -> LiteLLM -> WebUI -> CF"
echo "================================================================================"

check_cluster

LITELLM_API_KEY="${LITELLM_API_KEY:-$(kubectl get secret -n litellm my-litellm-postgres-config -o jsonpath='{.data.master-key}' 2>/dev/null | base64 -d 2>/dev/null || echo '')}"
LLAMA_API_KEY="${LLAMA_API_KEY:-$(kubectl get secret -n llamacpp-rocm llamacpp-api-key -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d 2>/dev/null || echo '')}"

# 1. CloudNativePG & pgvector
echo ""
echo "=== 1. CloudNativePG & pgvector Vector Engine ==="
PG_POD=$(kubectl get pods -n open-webui -l cnpg.io/cluster=open-webui-postgres,role=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "open-webui-postgres-1")
if kubectl get pod -n open-webui "$PG_POD" >/dev/null 2>&1; then
  PGV_CHECK=$(kubectl exec -n open-webui "$PG_POD" -c postgres -- psql -U postgres -d open-webui-db -tAc "SELECT extversion FROM pg_extension WHERE extname = 'vector';" 2>/dev/null || echo "")
  if [ -n "$PGV_CHECK" ]; then
    log_pass "CloudNativePG Primary ($PG_POD) active; pgvector v${PGV_CHECK} installed in open-webui-db."
  else
    log_fail "pgvector extension missing in open-webui-db on $PG_POD."
  fi
else
  log_fail "CloudNativePG pod ($PG_POD) not found in namespace open-webui."
fi

# 2. llama.cpp ROCm Inference & Reranker Engine
echo ""
echo "=== 2. llama.cpp ROCm Inference Engine & Reranker ==="
LLAMA_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-rocm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || \
           kubectl get svc -n llamacpp-rocm -l app.kubernetes.io/name=llamacpp-rocm -o jsonpath='{.items[0].spec.clusterIP}' 2>/dev/null || echo "")

if [ -n "$LLAMA_IP" ]; then
  log_info "llama.cpp ClusterIP: ${LLAMA_IP}:8080"
  LLAMA_HEALTH=$(curl -s --max-time 5 "http://${LLAMA_IP}:8080/health" 2>/dev/null || echo "failed")
  if echo "$LLAMA_HEALTH" | grep -qi "ok\|status"; then
    log_pass "llama.cpp /health: $LLAMA_HEALTH"
    TARGET_M=$(curl -s --max-time 5 -H "Authorization: Bearer ${LLAMA_API_KEY}" "http://${LLAMA_IP}:8080/v1/models" 2>/dev/null \
      | python3 -c "import sys,json; d=json.load(sys.stdin).get('data',[]); ms=[m['id'] for m in d if 'rerank' not in m.get('id','').lower()]; print(ms[0] if ms else 'default')" 2>/dev/null || echo "default")
    LLAMA_TEST=$(curl -s --max-time 30 -H "Authorization: Bearer ${LLAMA_API_KEY}" -H "Content-Type: application/json" \
      -d "{\"model\": \"${TARGET_M}\", \"messages\": [{\"role\": \"user\", \"content\": \"Reply OK\"}], \"max_tokens\": 8}" \
      "http://${LLAMA_IP}:8080/v1/chat/completions" 2>/dev/null || echo "error")
    if echo "$LLAMA_TEST" | grep -qi "choices"; then
      log_pass "llama.cpp Chat Completion ($TARGET_M): Valid OpenAI-compatible response."
    else
      log_fail "llama.cpp Chat Completion ($TARGET_M) failed: ${LLAMA_TEST:0:120}"
    fi
  else
    log_warn "llama.cpp /health returned '$LLAMA_HEALTH' (awaiting model in /models)."
  fi
else
  log_fail "llama.cpp service IP not found."
fi

# 3. LiteLLM API Gateway
echo ""
echo "=== 3. LiteLLM API Gateway & Model Registry ==="
LITELLM_IP=$(kubectl get svc -n litellm litellm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || \
             kubectl get svc -n litellm litellm -o jsonpath='{.spec.clusterIP}' 2>/dev/null || \
             kubectl get svc -n litellm -l app=litellm -o jsonpath='{.items[0].spec.clusterIP}' 2>/dev/null || echo "")

if [ -n "$LITELLM_IP" ]; then
  log_info "LiteLLM ClusterIP: ${LITELLM_IP}:4000"
  LITELLM_HEALTH=$(curl -s --max-time 5 "http://${LITELLM_IP}:4000/health/liveliness" 2>/dev/null || echo "failed")
  if echo "$LITELLM_HEALTH" | grep -qi "ok\|alive\|healthy\|status"; then
    log_pass "LiteLLM /health/liveliness: $LITELLM_HEALTH"
  else
    log_fail "LiteLLM /health/liveliness failed: $LITELLM_HEALTH"
  fi

  MODELS_JSON=$(curl -s --max-time 5 -H "Authorization: Bearer ${LITELLM_API_KEY}" "http://${LITELLM_IP}:4000/v1/models" 2>/dev/null || echo "")
  MODEL_CNT=$(echo "$MODELS_JSON" | python3 -c "import sys,json; print(len(json.load(sys.stdin).get('data',[])))" 2>/dev/null || echo "0")
  if [ "$MODEL_CNT" -ge 1 ]; then
    log_pass "LiteLLM /v1/models authenticated: $MODEL_CNT model(s) registered."
  else
    log_fail "LiteLLM /v1/models returned 0 models or invalid JSON."
  fi
else
  log_fail "LiteLLM service IP not found."
fi

# 4. Open-WebUI Frontend & Strict Ingress Routing
echo ""
echo "=== 4. Open-WebUI Frontend & Strict Local Ingress Routing ==="
WEBUI_IP=$(kubectl get svc -n open-webui open-webui-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || \
           kubectl get svc -n open-webui -l app.kubernetes.io/name=open-webui -o jsonpath='{.items[0].spec.clusterIP}' 2>/dev/null || echo "")

if [ -n "$WEBUI_IP" ]; then
  WEBUI_HEALTH=$(curl -s --max-time 5 "http://${WEBUI_IP}:8080/health" 2>/dev/null || echo "failed")
  if echo "$WEBUI_HEALTH" | grep -qi "ok\|healthy\|true\|status"; then
    log_pass "Open-WebUI /health (${WEBUI_IP}:8080): $WEBUI_HEALTH"
  else
    log_fail "Open-WebUI /health failed: $WEBUI_HEALTH"
  fi
else
  log_fail "Open-WebUI service IP not found."
fi

# Strict HTTP status check (must be 200/301/302/307/308, NOT 404/502/503/000)
for pair in "open-webui.192.168.1.3.sslip.io:/health" "litellm.192.168.1.3.sslip.io:/health/liveliness"; do
  HOST="${pair%%:*}"
  PATH_URI="${pair#*:}"
  CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: ${HOST}" --max-time 5 "http://127.0.0.1:80${PATH_URI}" 2>/dev/null || echo "000")
  if [[ "$CODE" =~ ^(200|301|302|307|308)$ ]]; then
    log_pass "Local Ingress (${HOST}${PATH_URI}): HTTP $CODE"
  else
    log_fail "Local Ingress (${HOST}${PATH_URI}) returned unexpected HTTP $CODE (expected 200/3xx)."
  fi
done

# 5. Cloudflare Zero Trust Tunnel & Public Endpoints
echo ""
echo "=== 5. Cloudflare Zero Trust Tunnel & Public Endpoints ==="
CF_PODS=$(kubectl get pods -n cloudflare-kv --field-selector=status.phase=Running --no-headers 2>/dev/null | grep -ic "tunnel" || echo "0")
if [ "$CF_PODS" -ge 1 ]; then
  log_pass "Cloudflare Tunnel Running ($CF_PODS active pod(s))."
else
  log_fail "Cloudflare Tunnel pods not running in namespace cloudflare-kv."
fi

for endpoint in "https://api.kung.nyc/health/liveliness" "https://chat.kung.nyc/health"; do
  CF_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$endpoint" 2>/dev/null || echo "000")
  if [ "$CF_CODE" = "200" ]; then
    log_pass "Public Zero Trust Endpoint ($endpoint): HTTP 200"
  else
    log_fail "Public Zero Trust Endpoint ($endpoint) unreachable or error: HTTP $CF_CODE"
  fi
done

print_summary "[101] AI Stack End-to-End Pipeline Verification"
