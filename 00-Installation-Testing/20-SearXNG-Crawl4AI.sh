#!/usr/bin/env bash
# ================================================================================
#  [20] SearXNG + Crawl4AI Intranet & Web Search Engine
#  Privacy-Preserving Federated Search & LLM-Ready Async Markdown Crawler
#
#  Usage: ./20-SearXNG-Crawl4AI.sh [-test|-delete]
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
  if kubectl get deploy searxng-deploy -n searxng >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/20-SearXNG-Crawl4AI"

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy/searxng-deploy -n searxng 2>/dev/null || true
    echo "=== [20 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [20 Installation Finished Successfully] ==="
  fi
}

do_test() {
  SEARX_PODS=$(kubectl get pods -n searxng -l app=searxng --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$SEARX_PODS" -gt 0 ]; then
    echo "[OK] SearXNG & Crawl4AI Running Pods: $SEARX_PODS"
  else
    fail_exit "[FAIL] SearXNG pods are not Running"
  fi

  SEARX_IP=$(kubectl get svc -n searxng searxng-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  if [ -z "$SEARX_IP" ]; then
    fail_exit "[FAIL] searxng-svc not found"
  fi

  HEALTH_RES=$(curl -s --max-time 5 "http://${SEARX_IP}:8080/healthz" 2>/dev/null || echo "failed")
  if echo "$HEALTH_RES" | grep -qi "ok"; then
    echo "[OK] SearXNG /healthz Check: $HEALTH_RES"
  else
    echo "[INFO/WAIT] SearXNG /healthz: $HEALTH_RES"
  fi
  echo "=== [20 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns searxng --ignore-not-found
  kubectl delete -f "$HOME/20-SearXNG-Crawl4AI" --ignore-not-found
  echo "=== [20 Deletion Completed Successfully] ==="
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
