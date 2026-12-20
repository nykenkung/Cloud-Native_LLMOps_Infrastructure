#!/usr/bin/env bash
# ================================================================================
#  [14] Valkey High-Performance In-Memory Cache (Redis 8.0 Drop-In)
#  Sub-Millisecond LLM Exact & Semantic Caching Layer for LiteLLM Gateway
#
#  Usage: ./14-Valkey-Cache.sh [-test|-delete]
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
  if kubectl get deploy litellm-valkey -n litellm >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/14-Valkey-Cache"

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy/litellm-valkey -n litellm 2>/dev/null || true
    echo "=== [14] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [14] Installation Finished Successfully ==="
  fi
}

do_test() {
  VALKEY_PODS=$(kubectl get pods -n litellm -l app=litellm-valkey --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$VALKEY_PODS" -gt 0 ]; then
    echo "[OK] Valkey Cache Running Pods: $VALKEY_PODS"
  else
    fail_exit "[FAIL] Valkey Cache pod is not Running"
  fi

  PING_RES=$(kubectl exec -n litellm deploy/litellm-valkey -c valkey -- valkey-cli ping 2>/dev/null || echo "failed")
  if echo "$PING_RES" | grep -qi "PONG"; then
    echo "[OK] Valkey PING/PONG Check: $PING_RES"
  else
    fail_exit "[FAIL] Valkey PING failed: $PING_RES"
  fi
  echo "=== [14] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete --ignore-not-found \
    -f "$HOME/14-Valkey-Cache/2-Valkey-ConfigMap.yaml" \
    -f "$HOME/14-Valkey-Cache/3-Valkey-Service.yaml" \
    -f "$HOME/14-Valkey-Cache/4-Valkey-NetworkPolicy.yaml" \
    -f "$HOME/14-Valkey-Cache/5-Valkey-PodMonitor.yaml"
  kubectl delete -f "$HOME/14-Valkey-Cache/5-Valkey-PodMonitor.yaml" --ignore-not-found
  echo "=== [14] Deletion Completed Successfully ==="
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