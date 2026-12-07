#!/usr/bin/env bash
# ================================================================================
#  [4] Helm 3 Package Manager
#  Helm CLI & Official Community Chart Repositories
#
#  Usage: ./04-Helm.sh [-test|-delete]
#         (No arguments: Install if new, or Re-apply & Refresh if already installed)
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
  if command -v helm >/dev/null 2>&1; then
    already_installed=1
    echo "Helm 3 is already installed. Re-initializing and updating repositories..."
  else
    echo "Installing Helm 3..."
    curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
    echo "Initializing official Helm chart repositories..."
  fi

  bash "$HOME/04-Helm/init-helm-repos.sh"

  if [ "$already_installed" -eq 1 ]; then
    echo "Updating Helm repositories..."
    helm repo update
    echo "=== [4 Re-apply & Refresh Completed Successfully] ==="
  else
    echo "=== [4 Installation Finished Successfully] ==="
  fi
}

do_test() {
  if command -v helm >/dev/null 2>&1; then
    HELM_VER=$(helm version --short 2>/dev/null)
    HELM_REPOS=$(helm repo list 2>/dev/null | tail -n +2 | wc -l)
    if [ "$HELM_REPOS" -gt 0 ]; then
      echo "[OK] Helm 3 ($HELM_VER) installed with $HELM_REPOS repositories configured"
    else
      fail_exit "[FAIL] Helm 3 installed but no repositories configured"
    fi
  else
    fail_exit "[FAIL] Helm 3 not found in PATH"
  fi
  echo "=== [4 Verification Completed Successfully] ==="
}

do_delete() {
  echo "Removing Helm 3 binary and cache..."
  sudo rm -f /usr/local/bin/helm
  rm -rf "$HOME/.config/helm" "$HOME/.cache/helm"
  echo "=== [4 Deletion Completed Successfully] ==="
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
