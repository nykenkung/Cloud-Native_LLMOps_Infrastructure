#!/usr/bin/env bash
# ================================================================================
#  [8] Ingress-Nginx Controller
#  Edge Ingress Controller & Local sslip.io HostNetwork Direct Routing
#
#  Usage: ./08-Ingress-Nginx.sh [-test|-delete]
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
  if helm status ingress-nginx -n ingress-nginx >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/08-Ingress-Nginx"
  helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
    -n ingress-nginx --create-namespace \
    --set controller.service.type=ClusterIP \
    --set controller.hostNetwork=true

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy -n ingress-nginx 2>/dev/null || true
    kubectl rollout restart ds -n ingress-nginx 2>/dev/null || true
    echo "=== [8 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [8 Installation Finished Successfully] ==="
  fi
}

do_test() {
  INGRESS_READY=$(kubectl get pods -n ingress-nginx --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$INGRESS_READY" -gt 0 ]; then
    echo "[OK] Ingress-Nginx Controller is Running ($INGRESS_READY pods)"
  else
    fail_exit "[FAIL] Ingress-Nginx pods are not Running"
  fi
  INGRESS_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://127.0.0.1:80" || echo "000")
  if [ "$INGRESS_CODE" = "000" ]; then
    fail_exit "[FAIL] Ingress HTTP 80 Check failed (unreachable)"
  else
    echo "[OK] Ingress HTTP 80 Check: HTTP $INGRESS_CODE"
  fi
  echo "=== [8 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns ingress-nginx --ignore-not-found
  helm uninstall ingress-nginx -n ingress-nginx --ignore-not-found
  echo "=== [8 Deletion Completed Successfully] ==="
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
