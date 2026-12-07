#!/usr/bin/env bash
# ================================================================================
#  [7] Cloudflare Tunnel
#  Cloudflare Zero Trust Dual-Replica Encrypted Tunnel (*.kung.nyc)
#
#  Usage: ./07-Cloudflare-Tunnel.sh [-test|-delete]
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
  if kubectl get deploy,sts -n cloudflare-kv --no-headers 2>/dev/null | grep -q .; then
    already_installed=1
  fi

  kubectl create namespace cloudflare-kv --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f "$HOME/07-Cloudflare-Tunnel"

  if [ "$already_installed" -eq 1 ]; then
    kubectl annotate externalsecret my-cloudflare-config -n external-secrets force-sync="$(date +%s)" --overwrite >/dev/null 2>&1 || true
    kubectl get externalsecret -n cloudflare-kv --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n cloudflare-kv force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n cloudflare-kv 2>/dev/null || true
    kubectl rollout restart sts -n cloudflare-kv 2>/dev/null || true
    echo "=== [7 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [7 Installation Finished Successfully] ==="
  fi
}

do_test() {
  CF_READY=$(kubectl get pods -n cloudflare-kv -l app=cloudflared-tunnel-pod --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$CF_READY" -gt 0 ]; then
    echo "[OK] Cloudflare Tunnel is Running ($CF_READY pods)"
  else
    fail_exit "[FAIL] Cloudflare Tunnel pods are not Running"
  fi
  echo "=== [7 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns cloudflare-kv --ignore-not-found
  kubectl delete -f "$HOME/07-Cloudflare-Tunnel" --ignore-not-found
  echo "=== [7 Deletion Completed Successfully] ==="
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
