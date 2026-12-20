#!/usr/bin/env bash
# ================================================================================
#  [10] Grafana & Prometheus LGTM Stack
#  Observability Stack, ServiceMonitors, Dashboards & Ingress
#
#  Usage: ./10-Grafana-Prometheus-Stack.sh [-test|-delete]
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
  if helm status lgtm-prometheus -n grafana >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/10-Grafana-Prometheus-Stack/1-Grafana-Namespace.yaml"
  kubectl apply -f "$HOME/10-Grafana-Prometheus-Stack/My-Grafana-ExternalSecret.yaml"
  helm upgrade --install lgtm-prometheus prometheus-community/kube-prometheus-stack \
    -n grafana --create-namespace \
    --set grafana.enabled=true \
    -f "$HOME/10-Grafana-Prometheus-Stack/My-Grafana-Config.yaml"
  kubectl apply -f "$HOME/10-Grafana-Prometheus-Stack/2-Grafana-Ingress.yaml"
  kubectl apply -f "$HOME/10-Grafana-Prometheus-Stack/3-Grafana-AI-Stack-Infra.yaml"
  kubectl apply -f "$HOME/10-Grafana-Prometheus-Stack/4-Grafana-Database-Cache.yaml"
  kubectl apply -f "$HOME/10-Grafana-Prometheus-Stack/5-Grafana-LLM-Inference.yaml"
  kubectl apply -f "$HOME/10-Grafana-Prometheus-Stack/6-Grafana-ComfyUI-GPU-Reverse-Proxy.yaml"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n grafana --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n grafana force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n grafana 2>/dev/null || true
    kubectl rollout restart sts -n grafana 2>/dev/null || true
    kubectl rollout restart ds -n grafana 2>/dev/null || true
    echo "=== [10] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [10] Installation Finished Successfully ==="
  fi
}

do_test() {
  local running es_ready
  running=$(kubectl get pods -n grafana --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$running" -gt 0 ] && echo "[OK] Grafana & Prometheus Running Pods: $running" || fail_exit "Grafana & Prometheus pods not Running"

  kubectl get crd podmonitors.monitoring.coreos.com >/dev/null 2>&1 \
    && echo "[OK] PodMonitor CRD established" \
    || fail_exit "PodMonitor CRD missing"

  local dash_cnt
  dash_cnt=$(kubectl get cm -n grafana -l grafana_dashboard=1 --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$dash_cnt" -ge 4 ] && echo "[OK] Grafana Domain Dashboards Provisioned: $dash_cnt" || echo "[WARN] Expected >= 4 dashboards, found $dash_cnt"

  es_ready=$(kubectl get externalsecret my-grafana-eso -n grafana -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$es_ready" = "True" ] && echo "[OK] ExternalSecret my-grafana-eso Ready=True" || echo "[WARN] ExternalSecret my-grafana-eso Ready=${es_ready:-Unknown}"

  if kubectl get servicemonitor llamacpp-rocm-monitor -n llamacpp-rocm >/dev/null 2>&1; then
    kubectl get events -n llamacpp-rocm --field-selector involvedObject.name=llamacpp-rocm-monitor,reason=InvalidConfiguration --no-headers 2>/dev/null | grep -q . \
      && echo "[WARN] llamacpp-rocm-monitor has InvalidConfiguration events (check my-llamacpp-secret)" \
      || echo "[OK] llamacpp-rocm-monitor has no InvalidConfiguration errors"
  fi
  echo "=== [10] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/10-Grafana-Prometheus-Stack" --ignore-not-found
  helm uninstall lgtm-prometheus -n grafana --ignore-not-found
  kubectl delete ns grafana --ignore-not-found
  echo "=== [10] Deletion Completed Successfully ==="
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