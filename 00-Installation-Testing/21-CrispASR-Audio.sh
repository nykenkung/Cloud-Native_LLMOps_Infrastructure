#!/usr/bin/env bash
# ================================================================================
#  [21] CrispASR Audio Engine (Qwen3-ASR-0.6B STT + CosyVoice3-0.5B TTS on ROCm/HIP)
#  OpenAI-Compatible `/v1/audio/transcriptions` & `/v1/audio/speech` + Gradio Studio
#
#  Usage: ./21-CrispASR-Audio.sh [-test|-delete]
#         (No arguments: Install if new, or Re-apply & Restart if already installed)
# ================================================================================
set -e

if [ -z "$KUBECONFIG" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

fail_exit() { echo -e "$1"; exit 1; }

do_install() {
  local already_installed=0
  if kubectl get deploy crispasr-deploy -n crispasr >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/21-CrispASR-Audio"

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy/crispasr-deploy -n crispasr 2>/dev/null || true
    echo "=== [21 CrispASR Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [21 CrispASR Installation Finished Successfully] ==="
  fi
}

do_test() {
  CRISPASR_PODS=$(kubectl get pods -n crispasr -l app=crispasr --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$CRISPASR_PODS" -gt 0 ]; then
    echo "[OK] CrispASR Audio Running Pods: $CRISPASR_PODS"
  else
    fail_exit "[FAIL] CrispASR Audio pods are not Running"
  fi

  CRISPASR_IP=$(kubectl get svc -n crispasr crispasr-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  if [ -z "$CRISPASR_IP" ]; then
    fail_exit "[FAIL] crispasr-svc not found"
  fi

  API_KEY=$(kubectl get secret -n crispasr crispasr-api-key -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
  if [ -z "$API_KEY" ]; then
    fail_exit "[FAIL] crispasr-api-key secret not found or empty"
  fi

  HEALTH_RES=$(curl -s --max-time 5 "http://${CRISPASR_IP}:8000/health" 2>/dev/null || echo "failed")
  if echo "$HEALTH_RES" | grep -qi '"status"[[:space:]]*:[[:space:]]*"ok"\|ok'; then
    echo "[OK] CrispASR /health Check: $HEALTH_RES"
  else
    fail_exit "[FAIL] CrispASR /health Check: $HEALTH_RES"
  fi

  READY_RES=$(curl -s --max-time 5 "http://${CRISPASR_IP}:8000/ready" 2>/dev/null || echo "failed")
  if echo "$READY_RES" | grep -qi "ready"; then
    echo "[OK] CrispASR /ready Check: $READY_RES"
  else
    fail_exit "[FAIL] CrispASR /ready Check (models may still be loading): $READY_RES"
  fi

  MODELS_RES=$(curl -s --max-time 5 -H "Authorization: Bearer ${API_KEY}" "http://${CRISPASR_IP}:8000/v1/models" 2>/dev/null || echo "")
  if echo "$MODELS_RES" | grep -q "cosyvoice3" && echo "$MODELS_RES" | grep -q "qwen3-asr"; then
    echo "[OK] CrispASR Models Registered: cstr/cosyvoice3-0.5b-2512-GGUF (TTS) + cstr/qwen3-asr-0.6b-GGUF (STT)"
  else
    fail_exit "[FAIL] Expected CosyVoice3 / Qwen3-ASR models missing: $MODELS_RES"
  fi

  echo "=== [21 CrispASR Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete -f "$HOME/21-CrispASR-Audio" --ignore-not-found
  kubectl delete ns crispasr --ignore-not-found
  sudo rm -f /opt/crispasr/venv/.ready_hip_v1
  echo "=== [21 CrispASR Deletion Completed Successfully] ==="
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
