#!/usr/bin/env bash
# ================================================================================
#  [5] External Secrets Operator (ESO)
#  Kubernetes External Secrets for Zero-Trust Credential Sync (GCP WIF)
#
#  Usage: ./05-External-Secrets-Operator.sh [-test|-delete]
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
  local DIR="$HOME/05-External-Secrets-Operator"
  local already_installed=0

  if helm status external-secrets -n external-secrets >/dev/null 2>&1; then
    already_installed=1
  fi

  echo "[1/4] Applying External Secrets Namespace..."
  kubectl apply -f "$DIR/1-External-Secrets-Namespace.yaml"

  echo "[2/4] Ensuring External Secrets Operator is installed..."
  if [ "$already_installed" -eq 0 ]; then
    helm upgrade --install external-secrets external-secrets/external-secrets \
      -n external-secrets --create-namespace \
      --set installCRDs=true
  else
    echo "[OK] External Secrets Operator Helm release already present."
  fi

  echo "[3/4] Applying GCP ClusterSecretStore (Must Replaced with your GCP Project ID)"
  kubectl apply -f "$DIR/Google-Cloud-Platform-CSS.yaml"
  echo "[OK] Google-Cloud-Platform-CSS.yaml applied successfully."

  echo "[4/4] Applying GCP WIF Credentials Secret"
  if [ -f "$DIR/wif-credentials.json" ]; then
    kubectl create secret generic gcp-wif-config \
      --from-file=config="$DIR/wif-credentials.json" \
      -n external-secrets --dry-run=client -o yaml | kubectl apply -f -
    echo "[OK] Secret gcp-wif-config created/updated successfully."
  else
    echo "[WARN] $DIR/wif-credentials.json not found."
    echo "Download From Google Cloud Workload Identity Federation and try again."
  fi

  if [ "$already_installed" -eq 1 ]; then
    echo ">>> Forcing ExternalSecrets re-sync across cluster..."
    kubectl get externalsecret -A --no-headers 2>/dev/null | awk '{print $1, $2}' | while read -r ns name; do
      if [ -n "$ns" ] && [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n "$ns" force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    echo ">>> Rolling out external-secrets deployments..."
    kubectl rollout restart deploy -n external-secrets 2>/dev/null || true
    echo "=== [5 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [5 Installation Finished Successfully] ==="
  fi
}

do_test() {
  echo ">>> Checking External Secrets Operator Pods..."
  ESO_READY=$(kubectl get pods -n external-secrets --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$ESO_READY" -gt 0 ]; then
    echo "[OK] External Secrets Operator is Running ($ESO_READY pods)"
  else
    fail_exit "[FAIL] External Secrets Operator pods are not Running"
  fi

  echo ">>> Checking ClusterSecretStore (gcp-secret-store)..."
  if kubectl get clustersecretstore gcp-secret-store >/dev/null 2>&1; then
    CSS_STATUS=$(kubectl get clustersecretstore gcp-secret-store -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "Unknown")
    kubectl get clustersecretstore
    if [ "$CSS_STATUS" = "True" ]; then
      echo "[OK] ClusterSecretStore 'gcp-secret-store' is Valid and Ready (True)"
    else
      fail_exit "[FAIL] ClusterSecretStore 'gcp-secret-store' status is: $CSS_STATUS"
    fi
  else
    fail_exit "[FAIL] ClusterSecretStore 'gcp-secret-store' not found."
  fi

  echo ">>> Checking Synced ExternalSecrets..."
  kubectl get externalsecrets -A 2>/dev/null || true

  echo "=== [5 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns external-secrets --ignore-not-found
  helm uninstall external-secrets -n external-secrets --ignore-not-found
  kubectl delete -f "$HOME/05-External-Secrets-Operator/Google-Cloud-Platform-CSS.yaml" --ignore-not-found
  echo "=== [5 Deletion Completed Successfully] ==="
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
