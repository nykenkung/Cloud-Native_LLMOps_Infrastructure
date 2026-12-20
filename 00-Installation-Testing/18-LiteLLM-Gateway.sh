#!/usr/bin/env bash
# ================================================================================
#  [18] LiteLLM API Gateway
#  OpenAI-Compatible Multi-Model Router, CNPG Database & Prometheus Metrics
#
#  Usage: ./18-LiteLLM-Gateway.sh [-test|-delete]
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
  if kubectl get deploy litellm-deploy -n litellm >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/18-LiteLLM-Gateway"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n litellm --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n litellm force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart -n litellm deploy/litellm-deploy
    kubectl rollout status -n litellm deploy/litellm-deploy
    echo "=== [18] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [18] Installation Finished Successfully ==="
  fi
}

do_test() {
  LITELLM_PODS=$(kubectl get pods -n litellm -l app=litellm --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$LITELLM_PODS" -gt 0 ]; then
    echo "[OK] LiteLLM Running Pods: $LITELLM_PODS"
  else
    fail_exit "[FAIL] LiteLLM pods are not Running"
  fi
  LITELLM_IP=$(kubectl get svc -n litellm litellm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  if [ -z "$LITELLM_IP" ]; then
    fail_exit "[FAIL] LiteLLM service IP not found in namespace litellm"
  fi
  LITELLM_HEALTH=$(curl -s --max-time 5 "http://${LITELLM_IP}:4000/health/liveliness" 2>/dev/null || echo "failed")
  if echo "$LITELLM_HEALTH" | grep -q "healthy\|ok\|alive"; then
    echo "[OK] LiteLLM /health/liveliness: $LITELLM_HEALTH"
  else
    fail_exit "[FAIL] LiteLLM /health/liveliness check failed: $LITELLM_HEALTH"
  fi
  INGRESS_API=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: litellm.192.168.1.3.sslip.io" --max-time 5 "http://127.0.0.1:80/health/liveliness" || echo "000")
  if [ "$INGRESS_API" = "200" ]; then
    echo "[OK] Ingress HTTP Route (litellm.192.168.1.3.sslip.io): HTTP $INGRESS_API"
  else
    fail_exit "[FAIL] Ingress HTTP Route (litellm.192.168.1.3.sslip.io) expected HTTP 200, got HTTP $INGRESS_API"
  fi
  echo "=== [18] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/18-LiteLLM-Gateway" --ignore-not-found
  kubectl delete ns litellm --ignore-not-found
  echo "=== [18] Deletion Completed Successfully ==="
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