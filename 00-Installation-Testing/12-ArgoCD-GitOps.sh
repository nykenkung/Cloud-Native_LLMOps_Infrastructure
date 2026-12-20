#!/usr/bin/env bash
# ================================================================================
#  [12] ArgoCD GitOps
#  Declarative Continuous Delivery Platform & Ingress
#
#  Usage: ./12-ArgoCD-GitOps.sh [-test|-delete]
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
  if kubectl get deploy,sts -n argocd --no-headers 2>/dev/null | grep -q .; then
    already_installed=1
  fi

  kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f "$HOME/12-ArgoCD-GitOps/1-ArgoCD-Namespace.yaml"
  if [ -f "$HOME/12-ArgoCD-GitOps/2-ArgoCD-Install.yaml" ]; then
    kubectl apply --server-side --force-conflicts -n argocd -f "$HOME/12-ArgoCD-GitOps/2-ArgoCD-Install.yaml"
  else
    kubectl apply --server-side --force-conflicts -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
  fi
  kubectl apply -f "$HOME/12-ArgoCD-GitOps/My-ArgoCD-ExternalSecret.yaml" || true
  kubectl apply -f "$HOME/12-ArgoCD-GitOps/3-ArgoCD-Ingress.yaml" || true

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n argocd --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n argocd force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n argocd 2>/dev/null || true
    kubectl rollout restart sts -n argocd 2>/dev/null || true
    echo "=== [12] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [12] Installation Finished Successfully ==="
  fi
}

do_test() {
  ARGOCD_READY=$(kubectl get pods -n argocd --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$ARGOCD_READY" -gt 0 ]; then
    echo "[OK] ArgoCD is Running ($ARGOCD_READY pods)"
  else
    fail_exit "[FAIL] ArgoCD pods are not Running"
  fi

  kubectl get ingress argocd-ingress -n argocd >/dev/null 2>&1 && echo "[OK] Ingress argocd-ingress present" || echo "[WARN] Ingress argocd-ingress missing"
  es_ready=$(kubectl get externalsecret my-argocd-eso -n argocd -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$es_ready" = "True" ] && echo "[OK] ExternalSecret my-argocd-eso Ready=True" || echo "[WARN] ExternalSecret my-argocd-eso Ready=${es_ready:-Unknown}"
  echo "=== [12] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/12-ArgoCD-GitOps" --ignore-not-found
  kubectl delete ns argocd --ignore-not-found
  echo "=== [12] Deletion Completed Successfully ==="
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