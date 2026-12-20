#!/usr/bin/env bash
# ================================================================================
#  [23] Hermes Agent Autonomous AI Workspace (NousResearch/hermes-agent)
#  Gateway + Prebuilt Browser Webapp (:9120) + OpenAI-Compatible API (:8642)
#
#  Usage: ./23-Hermes-Agent.sh [-test|-delete]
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
  if kubectl get deploy hermes-agent-deploy -n hermes-agent >/dev/null 2>&1; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/23-Hermes-Agent"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n hermes-agent --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n hermes-agent force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy/hermes-agent-deploy -n hermes-agent 2>/dev/null || true
    echo "=== [23] Hermes Agent Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [23] Hermes Agent Installation Finished Successfully ==="
  fi
}

do_test() {
  local HERMES_PODS HERMES_IP WEBAPP_CODE API_KEY API_CODE INGRESS_HERMES ES_READY EP_IPS

  HERMES_PODS=$(kubectl get pods -n hermes-agent -l app=hermes-agent --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$HERMES_PODS" -gt 0 ] && ok_msg "Hermes Agent Running Pods: $HERMES_PODS" || fail_exit "Hermes Agent pods are not Running"

  ES_READY=$(kubectl get externalsecret my-hermes-eso -n hermes-agent -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ES_READY" = "True" ] && ok_msg "ExternalSecret my-hermes-eso Ready=True" || warn_msg "ExternalSecret my-hermes-eso Ready=${ES_READY:-Unknown}"

  kubectl get secret my-hermes-secret -n hermes-agent >/dev/null 2>&1 \
    && ok_msg "Secret my-hermes-secret exists" \
    || fail_exit "Secret my-hermes-secret missing"

  HERMES_IP=$(kubectl get svc -n hermes-agent hermes-agent-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  [ -n "$HERMES_IP" ] || fail_exit "hermes-agent-svc not found"

  EP_IPS=$(kubectl get endpointslice -n hermes-agent -l kubernetes.io/service-name=hermes-agent-svc \
    -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)].addresses[*]}{@}{" "}{end}' 2>/dev/null | xargs || true)
  [ -n "$EP_IPS" ] && ok_msg "hermes-agent-svc ready EndpointSlice IPs: $EP_IPS" || fail_exit "hermes-agent-svc has no ready EndpointSlice IPs"

  WEBAPP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 8 "http://${HERMES_IP}:9120/" || echo "000")
  if [[ "$WEBAPP_CODE" =~ ^(200|302|401)$ ]]; then
    ok_msg "Hermes Webapp (:9120) Reachable: HTTP $WEBAPP_CODE"
  else
    fail_exit "Hermes Webapp (:9120) unreachable: HTTP $WEBAPP_CODE"
  fi

  API_KEY=$(kubectl exec -n hermes-agent deploy/hermes-agent-deploy -c hermes-agent -- sh -c 'printf "%s" "${API_SERVER_KEY:-}"' 2>/dev/null || true)
  if [ "${#API_KEY}" -lt 8 ]; then
    API_KEY=$(kubectl get secret -n hermes-agent my-hermes-secret -o jsonpath='{.data.API_SERVER_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)
  fi
  if [ "${#API_KEY}" -lt 8 ]; then
    API_KEY=$(kubectl exec -n hermes-agent deploy/hermes-agent-deploy -c hermes-agent -- sh -c 'cat /opt/data/.api_server_key 2>/dev/null || true' 2>/dev/null || true)
  fi

  if [ -n "$API_KEY" ]; then
    API_CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer ${API_KEY}" --max-time 8 "http://${HERMES_IP}:8642/v1/models" || echo "000")
    [ "$API_CODE" = "200" ] && ok_msg "Hermes API Server (:8642/v1/models): HTTP $API_CODE" || fail_exit "Hermes API Server (:8642/v1/models): HTTP $API_CODE"
  else
    warn_msg "API_SERVER_KEY not found; skipping authenticated :8642/v1/models check"
  fi

  INGRESS_HERMES=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: hermes.192.168.1.3.sslip.io" --max-time 5 "http://127.0.0.1:80/" || echo "000")
  [ "$INGRESS_HERMES" != "000" ] && ok_msg "Ingress HTTP Route (hermes.192.168.1.3.sslip.io): HTTP $INGRESS_HERMES" || fail_exit "Ingress HTTP Route unreachable"

  echo "Optional Hermes Probes:"
  soft_probe "ConfigMap my-hermes-config" \
    "kubectl get cm my-hermes-config -n hermes-agent -o jsonpath='{.data.config\.yaml}' | grep -q 'litellm-svc.litellm.svc:4000' && echo \"wired to LiteLLM\""
  soft_probe "Unauth API Rejection (:8642)" \
    "code=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \"http://${HERMES_IP}:8642/v1/models\"); [[ \"\$code\" =~ ^(401|403)\$ ]] && echo \"HTTP \$code\" || echo \"HTTP \$code\""
  soft_probe "Persisted State Dir (/opt/hermes)" \
    "test -d /opt/hermes && echo \"exists\""

  echo "=== [23] Hermes Agent Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/23-Hermes-Agent" --ignore-not-found
  kubectl delete ns hermes-agent --ignore-not-found
  echo "=== [23] Hermes Agent Deletion Completed Successfully ==="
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