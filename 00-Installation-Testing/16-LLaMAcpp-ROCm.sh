#!/usr/bin/env bash
# ================================================================================
#  [16] llama.cpp ROCm Inference Engine
#  AMD ROCm GPU Acceleration, Neutral HostPath Mount & Model Decoupling
#
#  Usage: ./16-LLaMAcpp-ROCm.sh [-test|-delete]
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
  if kubectl get deploy -n llamacpp-rocm --no-headers 2>/dev/null | grep -q .; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/16-LLaMAcpp-ROCm"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n llamacpp-rocm --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n llamacpp-rocm force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n llamacpp-rocm 2>/dev/null || true
    echo "=== [16 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [16 Installation Finished Successfully] ==="
  fi
}

do_test() {
  LLAMA_PODS=$(kubectl get pods -n llamacpp-rocm -l app=llamacpp-rocm --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$LLAMA_PODS" -gt 0 ]; then
    echo "[OK] llama.cpp ROCm Running Pods: $LLAMA_PODS"
  else
    fail_exit "[FAIL] llama.cpp ROCm pods are not Running"
  fi

  LLAMA_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-rocm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  if [ -z "$LLAMA_IP" ]; then
    fail_exit "[FAIL] llama.cpp service IP not found in namespace llamacpp-rocm"
  fi
  LLAMA_HEALTH=$(curl -s --max-time 5 "http://${LLAMA_IP}:8080/health" 2>/dev/null || echo "failed")
  if echo "$LLAMA_HEALTH" | grep -q "ok\|status"; then
    echo "[OK] llama.cpp /health: $LLAMA_HEALTH"
  else
    echo "[INFO/WAIT] llama.cpp /health: $LLAMA_HEALTH (waiting for model in /opt/models)"
  fi
  echo "=== [16 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns llamacpp-rocm --ignore-not-found
  kubectl delete -f "$HOME/16-LLaMAcpp-ROCm" --ignore-not-found
  echo "=== [16 Deletion Completed Successfully] ==="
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
