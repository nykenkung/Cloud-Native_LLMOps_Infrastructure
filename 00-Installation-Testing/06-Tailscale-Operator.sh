#!/usr/bin/env bash
# ================================================================================
#  [6] Tailscale Operator
#  Tailscale Mesh VPN Operator & ProxyGroup Cross-Network Routing
#
#  Usage: ./06-Tailscale-Operator.sh [-test|-delete]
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
  if helm status tailscale-operator -n tailscale >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/06-Tailscale-Operator"
  helm upgrade --install tailscale-operator tailscale/tailscale-operator \
    -n tailscale --create-namespace \
    --set oauth.secret=operator-oauth

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n tailscale --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n tailscale force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n tailscale 2>/dev/null || true
    kubectl rollout restart sts -n tailscale 2>/dev/null || true
    echo "=== [6 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [6 Installation Finished Successfully] ==="
  fi
}

do_test() {
  TAILSCALE_READY=$(kubectl get pods -n tailscale --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$TAILSCALE_READY" -gt 0 ]; then
    echo "[OK] Tailscale Operator is Running ($TAILSCALE_READY pods)"
  else
    fail_exit "[FAIL] Tailscale Operator pods are not Running"
  fi
  echo "=== [6 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns tailscale --ignore-not-found
  helm uninstall tailscale-operator -n tailscale --ignore-not-found
  kubectl delete -f "$HOME/06-Tailscale-Operator" --ignore-not-found
  echo "=== [6 Deletion Completed Successfully] ==="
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
