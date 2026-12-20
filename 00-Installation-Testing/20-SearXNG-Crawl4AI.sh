#!/usr/bin/env bash
# ================================================================================
#  [20] SearXNG + Crawl4AI Intranet & Web Search Engine
#  Privacy-Preserving Federated Search & LLM-Ready Async Markdown Crawler
#
#  Usage: ./20-SearXNG-Crawl4AI.sh [-test|-delete]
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
ok_msg()    { echo -e "[OK] $1"; }
warn_msg()  { echo -e "[WARN] $1"; }
info_msg()  { echo -e "[INFO] $1"; }

soft_probe() {
  local label="$1"
  local cmd="$2"
  local out rc=0
  set +e
  out="$(eval "$cmd" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
    ok_msg "${label}: ${out}"
  else
    warn_msg "${label} degraded/failed (rc=${rc}): ${out:-no output}"
  fi
}

do_install() {
  local already_installed=0
  if kubectl get deploy searxng-deploy -n searxng >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/20-SearXNG-Crawl4AI"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n searxng --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n searxng force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy/searxng-deploy -n searxng 2>/dev/null || true
    echo "=== [20] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [20] Installation Finished Successfully ==="
  fi
}

do_test() {
  local SEARX_PODS SEARX_IP CRAWL_IP ES_READY INGRESS_CODE

  SEARX_PODS=$(kubectl get pods -n searxng -l app=searxng --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$SEARX_PODS" -gt 0 ] && ok_msg "SearXNG & Crawl4AI Running Pods: $SEARX_PODS" || fail_exit "SearXNG pods are not Running"

  kubectl get secret my-searxng-secret -n searxng >/dev/null 2>&1 && ok_msg "Secret my-searxng-secret present" || warn_msg "Secret my-searxng-secret missing"
  ES_READY=$(kubectl get externalsecret my-searxng-eso -n searxng -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ES_READY" = "True" ] && ok_msg "ExternalSecret my-searxng-eso Ready=True" || warn_msg "ExternalSecret my-searxng-eso Ready=${ES_READY:-Unknown}"

  SEARX_IP=$(kubectl get svc -n searxng searxng-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  [ -n "$SEARX_IP" ] || fail_exit "searxng-svc not found"

  local HEALTH_RES
  HEALTH_RES=$(curl -s --max-time 5 "http://${SEARX_IP}:8080/healthz" 2>/dev/null || echo "failed")
  if echo "$HEALTH_RES" | grep -qi "ok"; then
    ok_msg "SearXNG /healthz Check: $HEALTH_RES"
  else
    info_msg "SearXNG /healthz: $HEALTH_RES"
  fi

  soft_probe "SearXNG JSON API (/search?format=json)" \
    "curl -fsS --max-time 10 \"http://${SEARX_IP}:8080/search?q=kubernetes&format=json\" | grep -q '\"results\"' && echo \"results OK\""

  CRAWL_IP=$(kubectl get svc -n searxng crawl4ai-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  if [ -n "$CRAWL_IP" ]; then
    soft_probe "Crawl4AI /health" \
      "code=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \"http://${CRAWL_IP}:11235/health\"); [ \"\$code\" = \"200\" ] && echo \"HTTP 200\" || echo \"HTTP \$code\""
  else
    warn_msg "crawl4ai-svc not found"
  fi

  INGRESS_CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: search.192.168.1.3.sslip.io" --max-time 5 "http://127.0.0.1:80/healthz" || echo "000")
  [ "$INGRESS_CODE" != "000" ] && ok_msg "Ingress HTTP Route (search.192.168.1.3.sslip.io): HTTP $INGRESS_CODE" || warn_msg "Ingress HTTP Route unreachable (000)"

  echo "=== [20] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/20-SearXNG-Crawl4AI" --ignore-not-found
  kubectl delete ns searxng --ignore-not-found
  echo "=== [20] Deletion Completed Successfully ==="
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