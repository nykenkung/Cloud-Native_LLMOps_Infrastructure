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
echo " [104] Multi-User Concurrency, Throughput, Tail Latency (P95/P99) & KEDA"
echo " Scope: Gateway Burst Routing, Parallel LLM Streams, TTFT/TPS & Autoscaling"
echo "================================================================================"

check_cluster

export LITELLM_API_KEY="${LITELLM_API_KEY:-$(kubectl get secret -n litellm my-litellm-postgres-config -o jsonpath='{.data.master-key}' 2>/dev/null | base64 -d 2>/dev/null || echo '')}"
LITELLM_IP=$(kubectl get svc -n litellm litellm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || kubectl get svc -n litellm litellm -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
LLAMA_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-rocm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")

if [ -z "$LITELLM_IP" ]; then
  fail_exit "LiteLLM service IP not found."
fi

# 1. Gateway HTTP Burst Routing Benchmark (Always runs)
echo ""
echo "=== 1. LiteLLM Gateway Burst Concurrency Benchmark (60 reqs / 12 threads) ==="
if python3 - "$LITELLM_IP" <<'PYEOF'
import sys, time, statistics, urllib.request, concurrent.futures

url = f"http://{sys.argv[1]}:4000/health/liveliness"
total_req, conc = 60, 12
latencies, errors = [], 0

def fetch():
    global errors
    t0 = time.perf_counter()
    try:
        with urllib.request.urlopen(urllib.request.Request(url), timeout=5) as r:
            if r.status != 200:
                errors += 1
    except Exception:
        errors += 1
    latencies.append((time.perf_counter() - t0) * 1000)

t_start = time.perf_counter()
with concurrent.futures.ThreadPoolExecutor(max_workers=conc) as ex:
    concurrent.futures.wait([ex.submit(fetch) for _ in range(total_req)])
dur = time.perf_counter() - t_start

latencies.sort()
p50 = statistics.median(latencies)
p95 = latencies[min(len(latencies)-1, int(len(latencies)*0.95))]
p99 = latencies[min(len(latencies)-1, int(len(latencies)*0.99))]
print(f"Completed: {total_req-errors}/{total_req} | Throughput: {total_req/dur:.1f} RPS | P50: {p50:.1f}ms | P95: {p95:.1f}ms | P99: {p99:.1f}ms")
sys.exit(1 if errors > 0 else 0)
PYEOF
then
  log_pass "Gateway Burst Concurrency: 0% error rate."
else
  log_fail "Gateway Burst Concurrency encountered failed requests."
fi

# 2. Live Streaming LLM Concurrency Benchmark
echo ""
echo "=== 2. Live Streaming LLM Concurrency (1, 2, 4 Parallel Streams) ==="
LLAMA_HEALTH=$(curl -s --max-time 3 "http://${LLAMA_IP}:8080/health" 2>/dev/null || echo "not_ready")
if echo "$LLAMA_HEALTH" | grep -qi "ok\|status"; then
  if PYTHONUNBUFFERED=1 python3 - "$LITELLM_IP" "${1:-}" <<'PYEOF'
import sys, os, json, time, statistics, urllib.request, concurrent.futures

url = f"http://{sys.argv[1]}:4000/v1/chat/completions"
headers = {"Authorization": f"Bearer {os.environ.get('LITELLM_API_KEY','')}", "Content-Type": "application/json"}

model_name = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else ""
if not model_name:
    try:
        req = urllib.request.Request(f"http://{sys.argv[1]}:4000/v1/models", headers=headers)
        with urllib.request.urlopen(req, timeout=5) as r:
            ms = [m["id"] for m in json.loads(r.read().decode()).get("data", []) if not m.get("mode", "").startswith("audio") and not any(k in m["id"].lower() for k in ("rerank", "kokoro", "asr", "tts", "stt", "whisper", "embed"))]
            if ms: model_name = ms[0]
    except Exception:
        pass
model_name = model_name or "default"

print(f"Target Model: {model_name}")
print(f"{'Conc':<6} | {'OK/Tot':<8} | {'Avg TTFT':<10} | {'P95 TTFT':<10} | {'Stream TPS':<11} | {'Agg TPS':<10}")
print("-" * 72)

any_fail = False
for conc in (1, 2, 4):
    ttfts, tpss, toks = [], [], []
    def run_stream():
        payload = json.dumps({
            "model": model_name,
            "messages": [{"role": "user", "content": "Explain Kubernetes networking in 3 concise sentences."}],
            "max_tokens": 96,
            "stream": True
        }).encode("utf-8")
        req = urllib.request.Request(url, data=payload, headers=headers)
        t0 = time.perf_counter()
        t_first, n_tok = None, 0
        try:
            with urllib.request.urlopen(req, timeout=90) as resp:
                for raw in resp:
                    ln = raw.decode("utf-8", errors="ignore").strip()
                    if ln.startswith("data: ") and not ln.endswith("[DONE]"):
                        if t_first is None:
                            t_first = time.perf_counter()
                        n_tok += 1
            t1 = time.perf_counter()
            if t_first and n_tok > 0:
                ttfts.append((t_first - t0) * 1000)
                gen_s = max(t1 - t_first, 0.001)
                tpss.append(n_tok / gen_s)
                toks.append(n_tok)
        except Exception:
            pass

    tb0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=conc) as ex:
        concurrent.futures.wait([ex.submit(run_stream) for _ in range(conc)])
    tb_dur = max(time.perf_counter() - tb0, 0.001)

    if len(ttfts) == conc:
        ttfts.sort()
        avg_ttft = statistics.mean(ttfts)
        p95_ttft = ttfts[min(len(ttfts)-1, int(len(ttfts)*0.95))]
        avg_tps = statistics.mean(tpss)
        agg_tps = sum(toks) / tb_dur
        print(f"{conc:<6} | {len(ttfts)}/{conc:<6} | {avg_ttft:>7.1f} ms | {p95_ttft:>7.1f} ms | {avg_tps:>7.2f} t/s | {agg_tps:>6.2f} t/s")
    else:
        print(f"{conc:<6} | {len(ttfts)}/{conc:<6} | FAILED")
        any_fail = True

sys.exit(1 if any_fail else 0)
PYEOF
  then
    log_pass "Live Streaming LLM Concurrency passed across 1, 2, 4 parallel streams."
  else
    log_fail "One or more parallel LLM streams failed."
  fi
else
  log_warn "llama.cpp not ready; skipped live LLM concurrency streaming."
fi

# 3. KEDA & HPA Telemetry Check
echo ""
echo "=== 3. KEDA ScaledObject & HPA Status ==="
if kubectl get scaledobject -n llamacpp-rocm >/dev/null 2>&1; then
  kubectl get scaledobject -n llamacpp-rocm
  log_pass "KEDA ScaledObject verified in llamacpp-rocm."
else
  log_warn "No KEDA ScaledObject found in llamacpp-rocm."
fi

print_summary "[104] Multi-User Concurrency & Throughput Benchmark"
