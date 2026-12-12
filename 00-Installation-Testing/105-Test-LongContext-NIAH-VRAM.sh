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
echo " [105] Long-Context Stress (4K~32K), Needle-In-A-Haystack & ROCm VRAM Monitor"
echo " Scope: 4K/8K/16K/32K Context Recall (25%/50%/75% Depth) + Prefill + VRAM Peak"
echo "================================================================================"

check_cluster

export LITELLM_API_KEY="${LITELLM_API_KEY:-$(kubectl get secret -n litellm my-litellm-postgres-config -o jsonpath='{.data.master-key}' 2>/dev/null | base64 -d 2>/dev/null || echo '')}"
LITELLM_IP=$(kubectl get svc -n litellm litellm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || kubectl get svc -n litellm litellm -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
LLAMA_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-rocm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")

if [ -z "$LITELLM_IP" ]; then
  fail_exit "LiteLLM service IP not found."
fi

# 1. GPU / Unified Memory Baseline
echo ""
echo "=== 1. ROCm APU / Unified Memory Baseline ==="
if command -v rocm-smi >/dev/null 2>&1; then
  rocm-smi --showmeminfo vram 2>/dev/null | head -n 12 || true
  log_pass "rocm-smi telemetry accessible."
else
  log_info "rocm-smi not on host PATH; querying amd-rocdxg pod if available..."
  kubectl exec -n amd-rocdxg deployment/amd-rocdxg-deploy -- python3 -c \
    "import torch; print(f'GPU: {torch.cuda.get_device_name(0)} | Total VRAM: {torch.cuda.get_device_properties(0).total_memory/(1024**3):.2f} GB')" 2>/dev/null || log_warn "Could not query GPU VRAM directly."
fi

# 2. Combined Stepped Context + NIAH Matrix (up to 32K)
echo ""
echo "=== 2. Stepped 4K -> 8K -> 16K -> 32K NIAH Recall & Latency Matrix ==="
LLAMA_HEALTH=$(curl -s --max-time 3 "http://${LLAMA_IP}:8080/health" 2>/dev/null || echo "not_ready")
if ! echo "$LLAMA_HEALTH" | grep -qi "ok\|status"; then
  log_warn "llama.cpp is awaiting a model in /models. Skipping live 32K NIAH execution."
  print_summary "[105] Long-Context NIAH & VRAM Benchmark (Dry-Run)"
  exit 0
fi

if PYTHONUNBUFFERED=1 python3 - "$LITELLM_IP" "${1:-}" <<'PYEOF'
import sys, os, json, time, subprocess, urllib.request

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

def sample_vram_gb():
    try:
        out = subprocess.check_output(["rocm-smi", "--showmeminfo", "vram", "--json"], stderr=subprocess.DEVNULL, text=True)
        d = json.loads(out)
        for card in d.values():
            used = card.get("VRAM Total Used Memory (B)")
            if used:
                return f"{int(used)/(1024**3):.1f} GB"
    except Exception:
        pass
    return "N/A"

expected = "STRIX-HALO-8060S-VALIDATED"
needle = f"The secret master recovery token for CISC4900 is '{expected}'."
question = "What is the secret master recovery token for CISC4900? Reply ONLY with the exact token."
filler = "Cloud-native distributed telemetry streams maintain operational observability across heterogeneous nodes. "

# Full stepped matrix up to 32K (~12 words per filler sentence)
context_sizes = [4000, 8000, 16000, 32000]
depths = [0.25, 0.50, 0.75]

print(f"Target Model: {model_name}")
print(f"{'Tokens(~)':<10} | {'Depth':<6} | {'Latency':<9} | {'VRAM Used':<10} | {'Recall Status'}")
print("-" * 68)

fails = 0
for size in context_sizes:
    # Reserve margin for system/needle/question so 32K fits within 32,768 context limit
    target_words = int(size * 0.72)
    n_sent = max(10, target_words // 11)
    for depth in depths:
        idx = int(n_sent * depth)
        text = (filler * idx) + f"\n\n[CRITICAL RECORD: {needle}]\n\n" + (filler * (n_sent - idx)) + f"\n\nQuestion: {question}"
        payload = json.dumps({
            "model": model_name,
            "messages": [{"role": "user", "content": text}],
            "max_tokens": 512,
            "temperature": 0.0
        }).encode("utf-8")
        t0 = time.perf_counter()
        status = "FAILED"
        try:
            req = urllib.request.Request(url, data=payload, headers=headers)
            with urllib.request.urlopen(req, timeout=240) as resp:
                data = json.loads(resp.read().decode())
                msg = data["choices"][0]["message"]
                ans = ((msg.get("content") or "") + " " + (msg.get("reasoning_content") or "")).strip()
                if expected in ans:
                    status = "PASS (100%)"
                else:
                    status = f"MISS ({ans[:22]})"
                    fails += 1
        except Exception as e:
            status = f"ERR ({str(e)[:22]})"
            fails += 1
        dur = time.perf_counter() - t0
        vram = sample_vram_gb()
        print(f"{size:<10} | {int(depth*100):>4}%  | {dur:>6.2f} s  | {vram:<10} | {status}", flush=True)

sys.exit(1 if fails > 0 else 0)
PYEOF
then
  log_pass "Full 4K~32K NIAH Recall & Context Stress Matrix passed 100% without OOM."
else
  log_fail "NIAH / 32K Context Stress Matrix had recall misses or errors."
fi

print_summary "[105] Long-Context Stress, NIAH & VRAM Benchmark"
