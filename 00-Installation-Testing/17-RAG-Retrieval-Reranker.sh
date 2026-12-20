#!/usr/bin/env bash
# ================================================================================
#  [17] RAG Retrieval Reranker (LLaMAcpp CPU Inference Engine)
#  Decoupled CPU Reranker Service, HostPath Mount & Model Preset
#
#  Usage: ./17-RAG-Retrieval-Reranker.sh [-test|-delete]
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
  if kubectl get deploy llamacpp-reranker-deploy -n llamacpp-rocm >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/17-RAG-Retrieval-Reranker"

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy/llamacpp-reranker-deploy -n llamacpp-rocm 2>/dev/null || true
    echo "=== [17] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [17] Installation Finished Successfully ==="
  fi
}

do_test() {
  RERANK_PODS=$(kubectl get pods -n llamacpp-rocm -l app=llamacpp-reranker --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$RERANK_PODS" -gt 0 ]; then
    echo "[OK] LLaMAcpp CPU Reranker Running Pods: $RERANK_PODS"
  else
    fail_exit "[FAIL] LLaMAcpp CPU Reranker pods are not Running"
  fi

  RERANK_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-reranker-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  if [ -z "$RERANK_IP" ]; then
    fail_exit "[FAIL] LLaMAcpp CPU Reranker service IP not found in namespace llamacpp-rocm"
  fi
  RERANK_HEALTH=$(curl -s --max-time 5 "http://${RERANK_IP}:8081/health" 2>/dev/null || echo "failed")
  if echo "$RERANK_HEALTH" | grep -q "ok\|status"; then
    echo "[OK] LLaMAcpp CPU Reranker /health (${RERANK_IP}:8081): $RERANK_HEALTH"
  else
    fail_exit "[FAIL] LLaMAcpp CPU Reranker /health check failed (${RERANK_IP}:8081): $RERANK_HEALTH"
  fi
  echo "=== [17] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete --ignore-not-found \
    -f "$HOME/17-RAG-Retrieval-Reranker/2-LLaMAcpp-Reranker-Deployment.yaml" \
    -f "$HOME/17-RAG-Retrieval-Reranker/3-LLaMAcpp-Reranker-Service.yaml" \
    -f "$HOME/17-RAG-Retrieval-Reranker/4-LLaMAcpp-Reranker-NetworkPolicy.yaml" \
    -f "$HOME/17-RAG-Retrieval-Reranker/5-LLaMAcpp-Reranker-ServiceMonitor.yaml" \
    -f "$HOME/17-RAG-Retrieval-Reranker/My-LLaMAcpp-Reranker-Config.yaml"
  echo "=== [17] Deletion Completed Successfully ==="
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