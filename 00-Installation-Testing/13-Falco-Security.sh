#!/usr/bin/env bash
# ================================================================================
#  [13] Falco Runtime Security
#  Modern eBPF Kernel Threat Detection & Falcosidekick UI Ingress
#
#  Usage: ./13-Falco-Security.sh [-test|-delete]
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
  if helm status falco -n falco >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/13-Falco-Security/1-Falco-Namespace.yaml"
  kubectl apply -f "$HOME/13-Falco-Security/My-Falco-ExternalSecret.yaml"
  helm upgrade --install falco falcosecurity/falco \
    -n falco --create-namespace \
    -f "$HOME/13-Falco-Security/My-Falco-Config.yaml"
  kubectl apply -f "$HOME/13-Falco-Security/2-Falco-Ingress.yaml"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n falco --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n falco force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n falco 2>/dev/null || true
    kubectl rollout restart ds -n falco 2>/dev/null || true
    echo "=== [13] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [13] Installation Finished Successfully ==="
  fi
}

do_test() {
  FALCO_READY=$(kubectl get pods -n falco --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$FALCO_READY" -gt 0 ]; then
    echo "[OK] Falco is Running ($FALCO_READY pods)"
  else
    fail_exit "[FAIL] Falco pods are not Running"
  fi

  kubectl get ingress falco-ingress -n falco >/dev/null 2>&1 && echo "[OK] Ingress falco-ingress present" || echo "[WARN] Ingress falco-ingress missing"
  es_ready=$(kubectl get externalsecret my-falco-eso -n falco -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$es_ready" = "True" ] && echo "[OK] ExternalSecret my-falco-eso Ready=True" || echo "[WARN] ExternalSecret my-falco-eso Ready=${es_ready:-Unknown}"
  echo "=== [13] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/13-Falco-Security" --ignore-not-found
  helm uninstall falco -n falco --ignore-not-found
  kubectl delete ns falco --ignore-not-found
  echo "=== [13] Deletion Completed Successfully ==="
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