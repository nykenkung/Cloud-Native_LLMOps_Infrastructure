#!/usr/bin/env bash
# ================================================================================
#  [6] CloudNativePG Database Operator
#  Enterprise HA PostgreSQL Operator, CRD Controller & pgvector Extension
#
#  Usage: ./06-CloudNativePG.sh [-test|-delete]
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
  if kubectl get deploy -n cnpg-system --no-headers 2>/dev/null | grep -q .; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/06-CloudNativePG/1-CloudNativePG-Namespace.yaml"
  echo "Applying CloudNativePG operator..."
  if [ -f "$HOME/06-CloudNativePG/2-CloudNativePG-Operator.yaml" ]; then
    kubectl apply --server-side -f "$HOME/06-CloudNativePG/2-CloudNativePG-Operator.yaml"
  else
    kubectl apply --server-side -f https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/main/releases/cnpg-1.25.0.yaml
  fi

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy -n cnpg-system 2>/dev/null || true
    echo "Waiting for CloudNativePG operator pod to be ready..."
    kubectl wait --namespace cnpg-system --for=condition=ready pod --selector=app.kubernetes.io/name=cloudnative-pg --timeout=90s
    echo "=== [6] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "Waiting for CloudNativePG operator pod to be ready..."
    kubectl wait --namespace cnpg-system --for=condition=ready pod --selector=app.kubernetes.io/name=cloudnative-pg --timeout=90s
    echo "=== [6] Installation Finished Successfully ==="
  fi
}

do_test() {
  CNPG_READY=$(kubectl get pods -n cnpg-system --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$CNPG_READY" -gt 0 ]; then
    echo "[OK] CloudNativePG Operator is Running ($CNPG_READY pods)"
  else
    fail_exit "[FAIL] CloudNativePG Operator pods are not Running"
  fi
  if kubectl get crd clusters.postgresql.cnpg.io >/dev/null 2>&1; then
    echo "[OK] CloudNativePG CRD clusters.postgresql.cnpg.io is registered"
  else
    fail_exit "[FAIL] CloudNativePG CRD clusters.postgresql.cnpg.io not found"
  fi

  # Verify pgvector extension capability
  if kubectl get pod -n open-webui open-webui-postgres-1 >/dev/null 2>&1; then
    PGV_STATUS=$(kubectl exec -n open-webui open-webui-postgres-1 -c postgres -- psql -U postgres -d my-open-webui-db -tAc "SELECT extname FROM pg_extension WHERE extname = 'vector';" 2>/dev/null || echo "")
    if [ "$PGV_STATUS" = "vector" ]; then
      echo "[OK] CloudNativePG pgvector extension is ENABLED in my-open-webui-db"
    else
      echo "[INFO] Enabling pgvector extension in my-open-webui-db..."
      if kubectl exec -n open-webui open-webui-postgres-1 -c postgres -- psql -U postgres -d my-open-webui-db -c "CREATE EXTENSION IF NOT EXISTS vector;" >/dev/null 2>&1; then
        echo "[OK] CloudNativePG pgvector extension initialized"
      else
        fail_exit "[FAIL] Failed to enable pgvector extension in my-open-webui-db"
      fi
    fi
  fi
  echo "=== [6] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/06-CloudNativePG" --ignore-not-found
  kubectl delete ns cnpg-system --ignore-not-found
  echo "=== [6] Deletion Completed Successfully ==="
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