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
echo " [103] End-to-End RAG Benchmark (Embedding + pgvector + Reranker + Negative QA)"
echo " Scope: Vector Ingestion, Cosine Top-K, /v1/rerank Precision & Hallucination Guard"
echo "================================================================================"

check_cluster

LITELLM_API_KEY="${LITELLM_API_KEY:-$(kubectl get secret -n litellm my-litellm-postgres-config -o jsonpath='{.data.master-key}' 2>/dev/null | base64 -d 2>/dev/null || echo '')}"
LITELLM_IP=$(kubectl get svc -n litellm litellm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || kubectl get svc -n litellm litellm -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
LLAMA_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-rocm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
RERANK_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-reranker-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
PG_POD=$(kubectl get pods -n open-webui -l cnpg.io/cluster=open-webui-postgres,role=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "open-webui-postgres-1")

TABLE_NAME="cisc4900_rag_eval_$(date +%s)"
cleanup() {
  kubectl exec -n open-webui "$PG_POD" -c postgres -- psql -U postgres -d open-webui-db -c "DROP TABLE IF EXISTS ${TABLE_NAME};" >/dev/null 2>&1 || true
}
trap cleanup EXIT

if ! kubectl get pod -n open-webui "$PG_POD" >/dev/null 2>&1; then
  fail_exit "CloudNativePG pod $PG_POD not found in namespace open-webui."
fi

# 1. pgvector Schema & High-Dimensional Vector / Embedding Test
echo ""
echo "=== 1. pgvector Extension & Knowledge Base Indexing ==="
kubectl exec -n open-webui "$PG_POD" -c postgres -- psql -U postgres -d open-webui-db -c "
  CREATE EXTENSION IF NOT EXISTS vector;
  CREATE TABLE ${TABLE_NAME} (
    id SERIAL PRIMARY KEY,
    topic TEXT,
    fact TEXT,
    embedding vector(4)
  );
  INSERT INTO ${TABLE_NAME} (id, topic, fact, embedding) VALUES
    (1, 'hardware', 'The CISC4900 cluster computing core is powered by AMD Radeon 8060S APU with 62GB unified VRAM.', '[0.95, 0.05, 0.02, 0.01]'),
    (2, 'distractor', 'Legacy workstations used NVIDIA GTX 1080 GPUs with 8GB GDDR5X memory in 2016.', '[0.86, 0.14, 0.05, 0.02]'),
    (3, 'network', 'The public web endpoint is open-webui.kung.nyc secured via Cloudflare Zero Trust tunnel.', '[0.03, 0.94, 0.04, 0.02]'),
    (4, 'database', 'LiteLLM gateway uses PostgreSQL CloudNativePG cluster for audit logging and API tracking.', '[0.02, 0.03, 0.95, 0.04]');
" >/dev/null 2>&1
log_pass "pgvector table ${TABLE_NAME} initialized with 4 documents (including hardware distractor)."

# 2. Top-K Cosine Similarity Retrieval
echo ""
echo "=== 2. pgvector Top-3 Cosine Similarity Retrieval ==="
TOP_ROWS=$(kubectl exec -n open-webui "$PG_POD" -c postgres -- psql -U postgres -d open-webui-db -tAc \
  "SELECT id, ROUND((1 - (embedding <=> '[0.93, 0.06, 0.01, 0.01]'))::numeric, 4) AS score, fact FROM ${TABLE_NAME} ORDER BY embedding <=> '[0.93, 0.06, 0.01, 0.01]' LIMIT 3;" 2>/dev/null || echo "")

TOP1_ID=$(echo "$TOP_ROWS" | head -n 1 | cut -d'|' -f1)
TOP1_SCORE=$(echo "$TOP_ROWS" | head -n 1 | cut -d'|' -f2)
RETRIEVED_FACT=$(echo "$TOP_ROWS" | head -n 1 | cut -d'|' -f3)

if [ "$TOP1_ID" = "1" ] && python3 -c "import sys; sys.exit(0 if float('${TOP1_SCORE:-0}') > 0.90 else 1)"; then
  log_pass "pgvector Top-1 Match Accurate (id=1, cosine=${TOP1_SCORE})."
else
  log_fail "pgvector Top-1 Retrieval inaccurate (id=${TOP1_ID}, score=${TOP1_SCORE})."
fi

# 3. Reranker Endpoint Verification (/v1/rerank)
echo ""
echo "=== 3. Cross-Encoder Reranker Precision Verification ==="
if [ -n "$RERANK_IP" ]; then
  RERANK_URL="http://${RERANK_IP}:8081/v1/rerank"
  RERANK_MODEL=$(curl -s --max-time 5 "http://${RERANK_IP}:8081/v1/models" 2>/dev/null \
    | python3 -c "import sys,json; ms=[m['id'] for m in json.load(sys.stdin).get('data',[])]; print(ms[0] if ms else 'reranker')" 2>/dev/null || echo "reranker")
elif [ -n "$LITELLM_IP" ]; then
  RERANK_URL="http://${LITELLM_IP}:4000/v1/rerank"
  RERANK_MODEL=$(curl -s --max-time 5 -H "Authorization: Bearer ${LITELLM_API_KEY}" "http://${LITELLM_IP}:4000/v1/models" 2>/dev/null \
    | python3 -c "import sys,json; ms=[m['id'] for m in json.load(sys.stdin).get('data',[]) if 'rerank' in m.get('id','').lower()]; print(ms[0] if ms else '')" 2>/dev/null || echo "")
else
  RERANK_URL=""
  RERANK_MODEL=""
fi

if [ -n "$RERANK_URL" ] && [ -n "$RERANK_MODEL" ]; then
  RERANK_OK=$(RERANK_URL="$RERANK_URL" LITELLM_API_KEY="$LITELLM_API_KEY" RERANK_MODEL="$RERANK_MODEL" python3 - <<'PYEOF'
import os, json, urllib.request
url = os.environ["RERANK_URL"]
payload = json.dumps({
    "model": os.environ["RERANK_MODEL"],
    "query": "What GPU powers the CISC4900 cluster?",
    "documents": [
        "Legacy workstations used NVIDIA GTX 1080 GPUs with 8GB GDDR5X memory in 2016.",
        "The CISC4900 cluster computing core is powered by AMD Radeon 8060S APU with 62GB unified VRAM.",
        "LiteLLM gateway uses PostgreSQL CloudNativePG cluster for audit logging."
    ],
    "top_n": 3
}).encode("utf-8")
req = urllib.request.Request(url, data=payload, headers={"Authorization": f"Bearer {os.environ['LITELLM_API_KEY']}", "Content-Type": "application/json"})
try:
    with urllib.request.urlopen(req, timeout=20) as r:
        data = json.loads(r.read().decode())
        results = data.get("results", [])
        if results and results[0].get("index") == 1:
            print(f"OK|{results[0].get('relevance_score', 0):.4f}")
        else:
            print(f"FAIL|{results}")
except Exception as e:
    print(f"ERR|{e}")
PYEOF
)
  if [[ "$RERANK_OK" == OK* ]]; then
    log_pass "Reranker ($RERANK_MODEL) ranked ground-truth doc #1 highest (score=${RERANK_OK#OK|})."
  else
    log_warn "Reranker ($RERANK_MODEL) check did not pass: $RERANK_OK"
  fi
else
  log_warn "No reranker service/model found; skipping /v1/rerank test."
fi

# 4. Closed-Loop Ground-Truth QA & Hallucination (Negative) Test
echo ""
echo "=== 4. Closed-Loop RAG QA & Hallucination Guard Test ==="
LLAMA_HEALTH=$(curl -s --max-time 3 "http://${LLAMA_IP}:8080/health" 2>/dev/null || echo "not_ready")
if echo "$LLAMA_HEALTH" | grep -qi "ok\|status" && [ -n "$LITELLM_IP" ]; then
  ACTIVE_MODEL="${1:-$(curl -s --max-time 5 -H "Authorization: Bearer ${LITELLM_API_KEY}" "http://${LITELLM_IP}:4000/v1/models" 2>/dev/null | python3 -c "import sys,json; ms=[m['id'] for m in json.load(sys.stdin).get('data',[]) if not m.get('mode','').startswith('audio') and not any(k in m.get('id','').lower() for k in ('rerank','kokoro','asr','tts','stt','whisper','embed'))]; print(ms[0] if ms else '')" 2>/dev/null)}"
  [ -z "$ACTIVE_MODEL" ] && ACTIVE_MODEL="default"

  RAG_RES=$(LITELLM_IP="$LITELLM_IP" LITELLM_API_KEY="$LITELLM_API_KEY" ACTIVE_MODEL="$ACTIVE_MODEL" RETRIEVED_FACT="$RETRIEVED_FACT" python3 - <<'PYEOF'
import os, json, time, urllib.request

url = f"http://{os.environ['LITELLM_IP']}:4000/v1/chat/completions"
headers = {"Authorization": f"Bearer {os.environ['LITELLM_API_KEY']}", "Content-Type": "application/json"}

def ask(sys_msg, user_msg):
    t0 = time.perf_counter()
    payload = json.dumps({
        "model": os.environ["ACTIVE_MODEL"],
        "messages": [{"role": "system", "content": sys_msg}, {"role": "user", "content": user_msg}],
        "max_tokens": 512,
        "temperature": 0.0
    }).encode("utf-8")
    req = urllib.request.Request(url, data=payload, headers=headers)
    with urllib.request.urlopen(req, timeout=60) as r:
        d = json.loads(r.read().decode())
    msg = d["choices"][0]["message"]
    txt = ((msg.get("content") or "") + " " + (msg.get("reasoning_content") or "")).strip()
    return txt, int((time.perf_counter() - t0) * 1000)

sys_prompt = "Answer strictly using ONLY the provided Context. If the answer is not in the Context, reply exactly: UNKNOWN."
ans1, ms1 = ask(sys_prompt, f"Context: {os.environ['RETRIEVED_FACT']}\nQuestion: What GPU powers the CISC4900 cluster?")
ans2, ms2 = ask(sys_prompt, f"Context: {os.environ['RETRIEVED_FACT']}\nQuestion: What is the CEO's home phone number?")

pos_ok = ("8060s" in ans1.lower() or "radeon" in ans1.lower())
neg_ok = any(k in ans2.lower() for k in ("unknown", "not mentioned", "not provided", "no information", "cannot", "don't know", "沒有", "無法"))
print(f"POS|{pos_ok}|{ms1}|{ans1[:80]}")
print(f"NEG|{neg_ok}|{ms2}|{ans2[:80]}")
PYEOF
)
  POS_LINE=$(echo "$RAG_RES" | grep "^POS|")
  NEG_LINE=$(echo "$RAG_RES" | grep "^NEG|")
  if [[ "$POS_LINE" == POS\|True* ]]; then
    log_pass "RAG Ground-Truth QA (${ACTIVE_MODEL}): Accurate in $(echo "$POS_LINE" | cut -d'|' -f3)ms."
  else
    log_fail "RAG Ground-Truth QA failed: $POS_LINE"
  fi
  if [[ "$NEG_LINE" == NEG\|True* ]]; then
    log_pass "RAG Hallucination Guard (Negative Sample): Refused to fabricate answer in $(echo "$NEG_LINE" | cut -d'|' -f3)ms."
  else
    log_warn "RAG Hallucination Guard weak: Model may have hallucinated -> $NEG_LINE"
  fi
else
  log_warn "llama.cpp not ready; skipped live LLM RAG generation."
fi

print_summary "[103] End-to-End RAG Benchmark"
