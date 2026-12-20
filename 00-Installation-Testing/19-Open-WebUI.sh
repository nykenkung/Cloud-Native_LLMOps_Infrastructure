#!/usr/bin/env bash
# ================================================================================
#  [19] Open-WebUI Frontend
#  Enterprise Chatbot UI, Knowledge Base RAG & CloudNativePG Storage
#
#  Usage: ./19-Open-WebUI.sh [-test|-delete]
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

fail_exit() { echo -e "[FAIL] $1" >&2; exit 1; }
ok_msg()    { echo -e "[OK] $1"; }
warn_msg()  { echo -e "[WARN] $1"; }
info_msg()  { echo -e "[INFO] $1"; }

do_install() {
  local already_installed=0
  if kubectl get deploy,sts -n open-webui --no-headers 2>/dev/null | grep -q .; then
    already_installed=1
  fi

  kubectl apply -f "$HOME/19-Open-WebUI"

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n open-webui --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n open-webui force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy -n open-webui 2>/dev/null || true
    kubectl rollout restart sts -n open-webui 2>/dev/null || true
    echo "=== [19] Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [19] Installation Finished Successfully ==="
  fi
}

check_feature_soft() {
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
    warn_msg "${label} check failed/degraded (rc=${rc}): ${out:-no output}"
  fi
}

check_feature_in_pod() {
  local pod="$1"
  local label="$2"
  local cmd="$3"
  local out rc=0

  set +e
  out="$(kubectl exec -n open-webui "$pod" -- sh -c "$cmd" 2>&1)"
  rc=$?
  set -e

  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
    ok_msg "${label}: ${out}"
  else
    warn_msg "${label} check failed/degraded (rc=${rc}): ${out:-no output}"
  fi
}

do_test() {
  local WEBUI_PODS WEBUI_IP WEBUI_HEALTH WEBUI_POD RERANK_CHECK INGRESS_WEBUI
  local CRISPASR_KEY

  WEBUI_PODS=$(kubectl get pods -n open-webui -l app=open-webui --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  if [ "$WEBUI_PODS" -gt 0 ]; then
    ok_msg "Open-WebUI Running Pods: $WEBUI_PODS"
  else
    fail_exit "Open-WebUI pods are not running"
  fi

  WEBUI_IP=$(kubectl get svc -n open-webui open-webui-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  [ -n "$WEBUI_IP" ] || fail_exit "Open-WebUI service IP not found in namespace open-webui"

  WEBUI_HEALTH=$(curl -s --max-time 5 "http://${WEBUI_IP}:8080/health" 2>/dev/null || echo "failed")
  if echo "$WEBUI_HEALTH" | grep -q "true\|ok"; then
    ok_msg "Open-WebUI /health: $WEBUI_HEALTH"
  else
    fail_exit "Open-WebUI /health check failed: $WEBUI_HEALTH"
  fi

  # Verify direct connection from Open-WebUI pod to llama.cpp Reranker
  WEBUI_POD=$(kubectl get pods -n open-webui -l app=open-webui --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -n "$WEBUI_POD" ]; then
    set +e
    RERANK_CHECK=$(kubectl exec -n open-webui "$WEBUI_POD" -- sh -c \
      'curl -s --max-time 5 http://llamacpp-reranker-svc.llamacpp-rocm.svc:8081/health 2>/dev/null || python3 -c "import urllib.request; print(urllib.request.urlopen(\"http://llamacpp-reranker-svc.llamacpp-rocm.svc:8081/health\", timeout=5).read().decode())" 2>/dev/null')
    set -e
    if echo "${RERANK_CHECK:-}" | grep -q "ok\|status"; then
      ok_msg "Open-WebUI -> llama.cpp Reranker direct connection: $RERANK_CHECK"
    else
      fail_exit "Open-WebUI -> llama.cpp Reranker direct connection failed: ${RERANK_CHECK:-failed}"
    fi
  fi

  INGRESS_WEBUI=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: open-webui.192.168.1.3.sslip.io" --max-time 5 "http://127.0.0.1:80" || echo "000")
  if [ "$INGRESS_WEBUI" = "000" ]; then
    fail_exit "Ingress HTTP Route (open-webui.192.168.1.3.sslip.io) unreachable"
  else
    ok_msg "Ingress HTTP Route (open-webui.192.168.1.3.sslip.io): HTTP $INGRESS_WEBUI"
  fi

  echo ""
  echo "Optional Feature Probes (SearXNG & Crawl4AI & CrispASR & ComfyUI):"

  if [ -n "$WEBUI_POD" ]; then
    # Web Search (SearXNG JSON + Crawl4AI)
    check_feature_in_pod "$WEBUI_POD" "Web Search (SearXNG)" \
      'code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 6 "http://searxng-svc.searxng.svc:8080/search?q=kubernetes&format=json"); echo "HTTP $code"; [ "$code" = "200" ]'
    check_feature_in_pod "$WEBUI_POD" "Web Loader (Crawl4AI)" \
      'code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 6 "http://crawl4ai-svc.searxng.svc:11235/health"); echo "HTTP $code"; [ "$code" = "200" ]'

    # TTS & STT (CrispASR)
    check_feature_in_pod "$WEBUI_POD" "Audio Engine (CrispASR /health)" \
      'curl -fsS --max-time 6 "http://crispasr-svc.crispasr.svc:8000/health" | head -c 120'

    CRISPASR_KEY=$(kubectl get secret -n crispasr my-crispasr-secret -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
    if [ -n "$CRISPASR_KEY" ]; then
      check_feature_in_pod "$WEBUI_POD" "Audio Models (TTS/STT)" \
        "curl -fsS --max-time 6 -H \"Authorization: Bearer ${CRISPASR_KEY}\" \"http://crispasr-svc.crispasr.svc:8000/v1/models\" | grep -oE '\"id\":\"[^\"]+\"' | tr '\\n' ' '"
    else
      warn_msg "Audio Models check skipped: crispasr/my-crispasr-secret[api-key] not found"
    fi

    # Image Generation (ComfyUI)
    check_feature_in_pod "$WEBUI_POD" "Image Gen (ComfyUI /system_stats)" \
      'curl -fsS --max-time 8 "http://comfyui-svc.comfyui.svc:8188/system_stats" | grep -q "devices" && echo "devices OK"'
  else
    warn_msg "Skipping in-pod probes: no Running Open-WebUI pod found"
  fi

  # Video Generation (Open-WebUI ConfigMap flags)
  check_feature_soft "Video Gen Config (Open-WebUI CM)" \
    'v1=$(kubectl get cm my-open-webui-cm -n open-webui -o jsonpath="{.data.ENABLE_VIDEO_GENERATION}" 2>/dev/null || true); v2=$(kubectl get cm my-open-webui-cm -n open-webui -o jsonpath="{.data.USER_PERMISSIONS_FEATURES_VIDEO_GENERATION}" 2>/dev/null || true); echo "ENABLE_VIDEO_GENERATION=${v1:-unset}, USER_PERMISSIONS_FEATURES_VIDEO_GENERATION=${v2:-unset}"; [ "$v1" = "true" ]'

  echo "=== [19] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/19-Open-WebUI" --ignore-not-found
  kubectl delete ns open-webui --ignore-not-found
  echo "=== [19] Deletion Completed Successfully ==="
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