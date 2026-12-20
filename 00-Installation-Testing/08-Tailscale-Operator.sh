#!/usr/bin/env bash
# ================================================================================
#  [8] Tailscale Operator
#  Tailscale Mesh VPN Operator & ProxyGroup Cross-Network Routing
#
#  Usage: ./08-Tailscale-Operator.sh [-test|-delete]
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

wait_for_proxygroup_crd() {
  echo "Waiting for CRD proxygroups.tailscale.com to be established..."
  for _ in $(seq 1 30); do
    if kubectl get crd proxygroups.tailscale.com >/dev/null 2>&1; then
      kubectl wait --for=condition=established crd/proxygroups.tailscale.com --timeout=120s
      return 0
    fi
    sleep 2
  done
  fail_exit "[FAIL] Timed out waiting for CRD proxygroups.tailscale.com."
}

do_install() {
  local DIR="$HOME/08-Tailscale-Operator"
  local already_installed=0
  if helm status tailscale-operator -n tailscale >/dev/null 2>&1; then
    already_installed=1
  fi

  # Apply Namespace & ExternalSecret first (CRD-independent)
  kubectl apply -f "$DIR/1-Tailscale-Namespace.yaml"
  kubectl apply -f "$DIR/My-Tailscale-ExternalSecret.yaml"

  # Install/upgrade Helm chart to install Tailscale CRDs (including ProxyGroup)
  helm upgrade --install tailscale-operator tailscale/tailscale-operator \
    -n tailscale --create-namespace \
    --set oauthSecretVolume.secret.secretName=my-tailscale-secret

  # Wait for ProxyGroup CRD, then apply ProxyGroup resource
  wait_for_proxygroup_crd
  kubectl apply -f "$DIR/2-Tailscale-ProxyGroup.yaml"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n tailscale --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n tailscale force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout status deploy/operator -n tailscale --timeout=180s 2>/dev/null || true
    kubectl rollout restart deploy -n tailscale 2>/dev/null || true
    kubectl rollout restart sts -n tailscale 2>/dev/null || true
    echo "=== [8] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [8] Installation Finished Successfully ==="
  fi
}

do_test() {
  kubectl get crd proxygroups.tailscale.com >/dev/null 2>&1 \
    && echo "[OK] CRD proxygroups.tailscale.com is established" \
    || fail_exit "[FAIL] CRD proxygroups.tailscale.com not found"

  kubectl get proxygroup tailscale-pg >/dev/null 2>&1 \
    && echo "[OK] ProxyGroup tailscale-pg present" \
    || fail_exit "ProxyGroup tailscale-pg missing"

  local es_status
  es_status=$(kubectl get externalsecret my-tailscale-eso -n tailscale -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  echo "[INFO] ExternalSecret my-tailscale-eso Ready=${es_status:-Unknown}"

  TAILSCALE_READY=$(kubectl get pods -n tailscale --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$TAILSCALE_READY" -gt 0 ]; then
    echo "[OK] Tailscale Operator is Running ($TAILSCALE_READY pods)"
  else
    fail_exit "[FAIL] Tailscale Operator pods are not Running"
  fi
  echo "=== [8] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/08-Tailscale-Operator" --ignore-not-found
  helm uninstall tailscale-operator -n tailscale --ignore-not-found
  kubectl delete ns tailscale --ignore-not-found
  echo "=== [8] Deletion Completed Successfully ==="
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