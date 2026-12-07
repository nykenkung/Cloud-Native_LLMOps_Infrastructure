#!/usr/bin/env bash
# ================================================================================
#  [11] Valkey High-Performance In-Memory Cache (Redis 8.0 Drop-In)
#  Sub-Millisecond LLM Exact & Semantic Caching Layer for LiteLLM Gateway
#
#  Usage: ./11-Valkey-Cache.sh [-test|-delete]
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
  if kubectl get deploy valkey-cache -n litellm >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/11-Valkey-Cache"

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy/valkey-cache -n litellm 2>/dev/null || true
    echo "=== [11 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [11 Installation Finished Successfully] ==="
  fi
}

do_test() {
  VALKEY_PODS=$(kubectl get pods -n litellm -l app=valkey-cache --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$VALKEY_PODS" -gt 0 ]; then
    echo "[OK] Valkey Cache Running Pods: $VALKEY_PODS"
  else
    fail_exit "[FAIL] Valkey Cache pod is not Running"
  fi

  PING_RES=$(kubectl exec -n litellm deploy/valkey-cache -- valkey-cli ping 2>/dev/null || echo "failed")
  if echo "$PING_RES" | grep -qi "PONG"; then
    echo "[OK] Valkey PING/PONG Check: $PING_RES"
  else
    fail_exit "[FAIL] Valkey PING failed: $PING_RES"
  fi
  echo "=== [11 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete -f "$HOME/11-Valkey-Cache" --ignore-not-found
  echo "=== [11 Deletion Completed Successfully] ==="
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
