#!/usr/bin/env bash
# ================================================================================
#  [5] Ingress-Nginx Controller
#  Edge Ingress Controller & Local sslip.io HostNetwork Direct Routing
#
#  Usage: ./05-Ingress-Nginx.sh [-test|-delete]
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
  if helm status ingress-nginx -n ingress-nginx >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/05-Ingress-Nginx"
  helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
    -n ingress-nginx --create-namespace \
    --set controller.service.type=ClusterIP \
    --set controller.hostNetwork=true \
    --set controller.config.add-headers=ingress-nginx/ingress-nginx-security-headers \
    --set controller.config.hide-headers=Server,X-Powered-By

  # Prevent RollingUpdate port conflict on single-node hostNetwork (80/443)
  kubectl patch deployment ingress-nginx-controller -n ingress-nginx \
  --type='merge' \
  -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}'

  if [ "$already_installed" -eq 1 ]; then
    kubectl rollout restart deploy -n ingress-nginx 2>/dev/null || true
    kubectl rollout restart ds -n ingress-nginx 2>/dev/null || true
    echo "=== [5] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [5] Installation Finished Successfully ==="
  fi
}

do_test() {
  local running pending terminating strategy code
  running=$(kubectl get pods -n ingress-nginx -l app.kubernetes.io/component=controller --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  pending=$(kubectl get pods -n ingress-nginx --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l | tr -d ' ')
  terminating=$(kubectl get pods -n ingress-nginx --no-headers 2>/dev/null | awk '$3=="Terminating"{c++} END{print c+0}')

  [ "$running" -eq 1 ] && echo "[OK] Ingress-Nginx Controller Running: $running pod" || fail_exit "Expected exactly 1 Running controller pod, got $running"
  [ "$pending" -eq 0 ] && echo "[OK] No Pending pods in ingress-nginx" || fail_exit "Found $pending Pending pod(s) in ingress-nginx (possible hostNetwork 80/443 conflict)"
  [ "$terminating" -eq 0 ] && echo "[OK] No Terminating pods in ingress-nginx" || fail_exit "Found $terminating Terminating pod(s) in ingress-nginx"

  strategy=$(kubectl get deploy ingress-nginx-controller -n ingress-nginx -o jsonpath='{.spec.strategy.type}' 2>/dev/null || true)
  [ "$strategy" = "Recreate" ] && echo "[OK] Strategy is Recreate" || echo "[WARN] Strategy is ${strategy:-unknown} (recommend Recreate for hostNetwork)"

  code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://127.0.0.1:80" || echo "000")
  [ "$code" != "000" ] && echo "[OK] Ingress HTTP 80 Check: HTTP $code (404 is expected without matching Host/default backend)" || fail_exit "Ingress HTTP 80 unreachable (000)"

  local first_host host_code
  first_host=$(kubectl get ingress -A -o jsonpath='{range .items[*]}{.spec.rules[0].host}{"\n"}{end}' 2>/dev/null | head -n 1 || true)
  if [ -n "$first_host" ]; then
    host_code=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: ${first_host}" --max-time 5 "http://127.0.0.1:80/" || echo "000")
    echo "[INFO] Sample Ingress Host (${first_host}): HTTP ${host_code}"
  fi
  echo "=== [5] Verification Completed Successfully ==="
}

do_delete() {
  helm uninstall ingress-nginx -n ingress-nginx --ignore-not-found
  kubectl delete ns ingress-nginx --ignore-not-found
  echo "=== [5] Deletion Completed Successfully ==="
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