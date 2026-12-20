#!/usr/bin/env bash
# ================================================================================
#  [11] JuiceFS CSI Driver
#  Distributed POSIX Storage Driver & Cloudflare R2 StorageClass
#
#  Usage: ./11-JuiceFS-CSI-Driver.sh [-test|-delete]
#         (No arguments: Install if new, or Re-apply & Restart if already installed)
# ================================================================================
set -euo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

fail_exit() { echo -e "[FAIL] $1" >&2; exit 1; }

do_install() {
  local already_installed=0
  helm status juicefs-csi-driver -n kube-system >/dev/null 2>&1 && already_installed=1

  kubectl apply -f "$HOME/11-JuiceFS-CSI-Driver"
  sudo mount --make-shared / 2>/dev/null || true
  helm upgrade --install juicefs-csi-driver juicefs/juicefs-csi-driver -n kube-system

  if [ "$already_installed" -eq 1 ]; then
    kubectl annotate externalsecret my-cloudflare-juicefs-eso -n kube-system force-sync="$(date +%s)" --overwrite >/dev/null 2>&1 || true
    kubectl rollout restart sts -n kube-system -l app.kubernetes.io/name=juicefs-csi-driver 2>/dev/null || true
    kubectl rollout restart ds -n kube-system -l app.kubernetes.io/name=juicefs-csi-driver 2>/dev/null || true
    kubectl rollout restart deploy -n kube-system -l app.kubernetes.io/name=juicefs-csi-driver 2>/dev/null || true
  fi
  echo "=== [11] JuiceFS Ready ==="
}

do_test() {
  local running es_ready
  running=$(kubectl get pods -n kube-system -l app.kubernetes.io/name=juicefs-csi-driver --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$running" -gt 0 ] && echo "[OK] JuiceFS CSI Driver Running: $running pods" || fail_exit "JuiceFS CSI Driver pods not Running"

  kubectl get sc cloudflare-juicefs-sc >/dev/null 2>&1 && echo "[OK] StorageClass cloudflare-juicefs-sc exists" || fail_exit "StorageClass cloudflare-juicefs-sc missing"
  kubectl get cluster cloudflare-juicefs-postgres -n kube-system >/dev/null 2>&1 && echo "[OK] CNPG cloudflare-juicefs-postgres exists" || echo "[WARN] CNPG cloudflare-juicefs-postgres missing"

  es_ready=$(kubectl get externalsecret my-cloudflare-juicefs-eso -n kube-system -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$es_ready" = "True" ] && echo "[OK] ExternalSecret my-cloudflare-juicefs-eso Ready=True" || echo "[WARN] ExternalSecret my-cloudflare-juicefs-eso Ready=${es_ready:-Unknown}"

  if kubectl get crd podmonitors.monitoring.coreos.com >/dev/null 2>&1; then
    kubectl get podmonitor cloudflare-juicefs-postgres-monitor -n kube-system >/dev/null 2>&1 \
      && echo "[OK] PodMonitor cloudflare-juicefs-postgres-monitor present" \
      || echo "[WARN] PodMonitor CRD exists but cloudflare-juicefs-postgres-monitor not applied"
  fi
  echo "=== [11] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/11-JuiceFS-CSI-Driver" --ignore-not-found
  helm uninstall juicefs-csi-driver -n kube-system --ignore-not-found
  echo "=== [11] Deletion Completed Successfully ==="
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