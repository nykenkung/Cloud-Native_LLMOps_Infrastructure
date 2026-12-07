#!/usr/bin/env bash
# ================================================================================
#  [14] Grafana & Prometheus LGTM Stack
#  Observability Stack, ServiceMonitors, Dashboards & Ingress
#
#  Usage: ./14-Grafana-Prometheus-Stack.sh [-test|-delete]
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
  if helm status lgtm-prometheus -n grafana >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/14-Grafana-Prometheus-Stack/1-Grafana-Namespace.yaml"
  kubectl apply -f "$HOME/14-Grafana-Prometheus-Stack/My-Grafana-ExternalSecret.yaml"
  helm upgrade --install lgtm-prometheus prometheus-community/kube-prometheus-stack \
    -n grafana --create-namespace \
    --set grafana.enabled=true \
    -f "$HOME/14-Grafana-Prometheus-Stack/My-Grafana-Config.yaml"
  kubectl apply -f "$HOME/14-Grafana-Prometheus-Stack/2-Grafana-Ingress.yaml"
  kubectl apply -f "$HOME/14-Grafana-Prometheus-Stack/3-Grafana-LLaMAcpp-ROCm.yaml"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n grafana --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n grafana force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n grafana 2>/dev/null || true
    kubectl rollout restart sts -n grafana 2>/dev/null || true
    kubectl rollout restart ds -n grafana 2>/dev/null || true
    echo "=== [14 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [14 Installation Finished Successfully] ==="
  fi
}

do_test() {
  GRAFANA_PODS=$(kubectl get pods -n grafana --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$GRAFANA_PODS" -gt 0 ]; then
    echo "[OK] Grafana & Prometheus Running Pods: $GRAFANA_PODS"
  else
    fail_exit "[FAIL] Grafana & Prometheus pods are not Running"
  fi
  echo "=== [14 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns grafana --ignore-not-found
  kubectl delete -f "$HOME/14-Grafana-Prometheus-Stack" --ignore-not-found
  helm uninstall lgtm-prometheus -n grafana --ignore-not-found
  echo "=== [14 Deletion Completed Successfully] ==="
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
