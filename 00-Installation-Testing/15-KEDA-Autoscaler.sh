#!/usr/bin/env bash
# ================================================================================
#  [15] KEDA Event-Driven Autoscaler
#  Kubernetes Event-Driven Autoscaling (KEDA) & ScaledObjects
#
#  Usage: ./15-KEDA-Autoscaler.sh [-test|-delete]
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
  if helm status keda -n keda >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/15-KEDA-Autoscaler"
  helm upgrade --install keda kedacore/keda -n keda --create-namespace

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy -n keda 2>/dev/null || true
    echo "=== [15 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [15 Installation Finished Successfully] ==="
  fi
}

do_test() {
  KEDA_PODS=$(kubectl get pods -n keda --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$KEDA_PODS" -gt 0 ]; then
    echo "[OK] KEDA Running Pods: $KEDA_PODS"
  else
    fail_exit "[FAIL] KEDA pods are not Running"
  fi
  KEDA_SCALED_OBJECTS=$(kubectl get scaledobjects -A --no-headers 2>/dev/null | wc -l)
  echo "[OK] KEDA ScaledObjects Registered: $KEDA_SCALED_OBJECTS"
  echo "=== [15 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns keda --ignore-not-found
  helm uninstall keda -n keda --ignore-not-found
  kubectl delete -f "$HOME/15-KEDA-Autoscaler" --ignore-not-found
  echo "=== [15 Deletion Completed Successfully] ==="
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
