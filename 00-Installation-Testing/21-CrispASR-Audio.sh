#!/usr/bin/env bash
# ================================================================================
#  [21] CrispASR Audio Engine (Kokoro-ONNX TTS + Qwen3-ASR-0.6B STT)
#  OpenAI-Compatible `/v1/audio/speech` & `/v1/audio/transcriptions`
#
#  Usage: ./21-CrispASR-Audio.sh [-test|-delete]
#         (No arguments: Install if new, or Re-apply & Restart if already installed)
# ================================================================================
set -euo pipefail

if [ -z "$KUBECONFIG" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

fail_exit() { echo -e "[FAIL] $1" >&2; exit 1; }
ok_msg()    { echo -e "[OK] $1"; }
warn_msg()  { echo -e "[WARN] $1"; }

soft_probe() {
  local label="$1"
  local cmd="$2"
  local out rc=0
  set +e
  out="$(eval "$cmd" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
    ok_msg "${label}: ${out}"
  else
    warn_msg "${label} degraded/failed (rc=${rc}): ${out:-no output}"
  fi
}

do_install() {
  local already_installed=0
  if kubectl get deploy crispasr-deploy -n crispasr >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/21-CrispASR-Audio"

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy/crispasr-deploy -n crispasr 2>/dev/null || true
    echo "=== [21] CrispASR Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [21] CrispASR Installation Finished Successfully ==="
  fi
}

do_test() {
  local CRISPASR_PODS CRISPASR_IP API_KEY HEALTH_RES READY_RES MODELS_RES AUTH_CHECK INGRESS_CRISP ES_READY

  CRISPASR_PODS=$(kubectl get pods -n crispasr -l app=crispasr --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$CRISPASR_PODS" -gt 0 ] && ok_msg "CrispASR Audio Running Pods: $CRISPASR_PODS" || fail_exit "CrispASR Audio pods are not Running"

  ES_READY=$(kubectl get externalsecret my-crispasr-eso -n crispasr -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ES_READY" = "True" ] && ok_msg "ExternalSecret my-crispasr-eso Ready=True" || warn_msg "ExternalSecret my-crispasr-eso Ready=${ES_READY:-Unknown}"

  CRISPASR_IP=$(kubectl get svc -n crispasr crispasr-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  [ -n "$CRISPASR_IP" ] || fail_exit "crispasr-svc not found"

  API_KEY=$(kubectl get secret -n crispasr my-crispasr-secret -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
  [ -n "$API_KEY" ] || fail_exit "my-crispasr-secret secret not found or empty"

  HEALTH_RES=$(curl -s --max-time 5 "http://${CRISPASR_IP}:8000/health" 2>/dev/null || echo "failed")
  if echo "$HEALTH_RES" | grep -qi '"status"[[:space:]]*:[[:space:]]*"ok"\|ok'; then
    ok_msg "CrispASR /health Check: $HEALTH_RES"
  else
    fail_exit "CrispASR /health Check: $HEALTH_RES"
  fi

  READY_RES=$(curl -s --max-time 5 "http://${CRISPASR_IP}:8000/ready" 2>/dev/null || echo "failed")
  if echo "$READY_RES" | grep -qi "ready"; then
    ok_msg "CrispASR /ready Check: $READY_RES"
  else
    fail_exit "CrispASR /ready Check (models may still be loading): $READY_RES"
  fi

  MODELS_RES=$(curl -s --max-time 5 -H "Authorization: Bearer ${API_KEY}" "http://${CRISPASR_IP}:8000/v1/models" 2>/dev/null || echo "")
  if echo "$MODELS_RES" | grep -q "thewh1teagle/kokoro-onnx" && echo "$MODELS_RES" | grep -q "cstr/qwen3-asr-0.6b-GGUF"; then
    ok_msg "CrispASR Models Registered: thewh1teagle/kokoro-onnx (TTS) + cstr/qwen3-asr-0.6b-GGUF (STT)"
  else
    fail_exit "Expected thewh1teagle/kokoro-onnx (TTS) / cstr/qwen3-asr-0.6b-GGUF (STT) models missing: $MODELS_RES"
  fi

  AUTH_CHECK=$(kubectl get secret -n crispasr my-crispasr-secret -o jsonpath='{.data.auth}' 2>/dev/null || echo "")
  [ -n "$AUTH_CHECK" ] && ok_msg "CrispASR Ingress Basic Auth Secret (my-crispasr-secret[auth]) Present" || fail_exit "CrispASR Ingress Basic Auth Secret missing"

  INGRESS_CRISP=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: crispasr.192.168.1.3.sslip.io" --max-time 5 "http://127.0.0.1:80/health" || echo "000")
  [ "$INGRESS_CRISP" = "401" ] && ok_msg "Ingress HTTP Route Basic Auth Enforced: HTTP $INGRESS_CRISP" || fail_exit "Expected HTTP 401 from Basic Auth Ingress, got HTTP $INGRESS_CRISP"

  echo "--- Optional Audio Probes (Non-Blocking) ---"
  soft_probe "Voices Endpoint (/v1/audio/voices)" \
    "curl -fsS --max-time 8 -H \"Authorization: Bearer ${API_KEY}\" \"http://${CRISPASR_IP}:8000/v1/audio/voices\" | grep -q '\"voices\"' && echo \"voices OK\""
  soft_probe "TTS Speech Synthesis Probe" \
    "bytes=\$(curl -fsS --max-time 30 -H \"Authorization: Bearer ${API_KEY}\" -H \"Content-Type: application/json\" -d '{\"model\":\"thewh1teagle/kokoro-onnx\",\"voice\":\"af_heart\",\"input\":\"OK\",\"response_format\":\"mp3\"}' \"http://${CRISPASR_IP}:8000/v1/audio/speech\" | wc -c); [ \"\$bytes\" -gt 1024 ] && echo \"\${bytes} bytes\""
  soft_probe "Persisted venv Marker (/opt/crispasr)" \
    "test -f /opt/crispasr/venv/.ready_cpu_kokoro_onnx_v1 && echo \"ready\""

  echo "=== [21] CrispASR Verification Completed Successfully ==="
}

do_delete() {
  for f in "$HOME/21-CrispASR-Audio"/*.yaml; do
    [ -e "$f" ] && kubectl delete -f "$f" --ignore-not-found
  done
  kubectl delete ns crispasr --ignore-not-found
  sudo rm -f /opt/crispasr/venv/.ready_cpu_kokoro_onnx_v1
  echo "=== [21] CrispASR Deletion Completed Successfully ==="
}

case "${1:-}" in
  "")      do_install ;;
  -test)   do_test ;;
  -delete) do_delete ;;
  *)
    echo "Usage: $0 [-test|-delete]"
    exit 1
    ;;
esac