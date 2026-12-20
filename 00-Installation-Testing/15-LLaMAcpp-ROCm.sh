#!/usr/bin/env bash
# ================================================================================
#  [15] llama.cpp ROCm Inference Engine
#  AMD ROCm GPU Acceleration, Neutral HostPath Mount & Model Decoupling
#
#  Usage: ./15-LLaMAcpp-ROCm.sh [-test|-delete]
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

fail_exit() { echo -e "$1"; exit 1; }

do_install() {
  local already_installed=0
  if kubectl get deploy -n llamacpp-rocm --no-headers 2>/dev/null | grep -q .; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/15-LLaMAcpp-ROCm"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n llamacpp-rocm --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n llamacpp-rocm force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n llamacpp-rocm 2>/dev/null || true
    echo "=== [15] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [15] Installation Finished Successfully ==="
  fi
}

do_test() {
  local running es_ready llama_ip llama_health
  running=$(kubectl get pods -n llamacpp-rocm -l app=llamacpp-rocm --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$running" -gt 0 ] && echo "[OK] llama.cpp ROCm Running Pods: $running" || fail_exit "llama.cpp ROCm pods not Running"

  kubectl get secret my-llamacpp-secret -n llamacpp-rocm >/dev/null 2>&1 \
    && echo "[OK] Secret my-llamacpp-secret present" \
    || echo "[WARN] Secret my-llamacpp-secret missing (ServiceMonitor/KEDA will warn)"

  es_ready=$(kubectl get externalsecret my-llamacpp-eso -n llamacpp-rocm -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$es_ready" = "True" ] && echo "[OK] ExternalSecret my-llamacpp-eso Ready=True" || echo "[WARN] ExternalSecret my-llamacpp-eso Ready=${es_ready:-Unknown}"

  if kubectl get scaledobject llamacpp-rocm-scaler -n llamacpp-rocm >/dev/null 2>&1; then
    kubectl get events -n llamacpp-rocm --field-selector involvedObject.name=llamacpp-rocm-scaler,reason=KEDAScalerFailed --no-headers 2>/dev/null | grep -q . \
      && echo "[WARN] llamacpp-rocm-scaler has KEDAScalerFailed events (check my-llamacpp-secret)" \
      || echo "[OK] llamacpp-rocm-scaler has no KEDAScalerFailed errors"
  fi

  llama_ip=$(kubectl get svc -n llamacpp-rocm llamacpp-rocm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  [ -n "$llama_ip" ] || fail_exit "llamacpp-rocm-svc IP not found"
  llama_health=$(curl -s --max-time 5 "http://${llama_ip}:8080/health" 2>/dev/null || echo "failed")
  if echo "$llama_health" | grep -q "ok\|status"; then
    echo "[OK] llama.cpp /health: $llama_health"
  else
    echo "[INFO/WAIT] llama.cpp /health: $llama_health"
  fi
  echo "=== [15] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/15-LLaMAcpp-ROCm" --ignore-not-found
  kubectl delete ns llamacpp-rocm --ignore-not-found
  echo "=== [15] Deletion Completed Successfully ==="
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