#!/usr/bin/env bash
# ================================================================================
#  [19] Open-WebUI Frontend
#  Enterprise Chatbot UI, Knowledge Base RAG & CloudNativePG Storage
#
#  Usage: ./19-Open-WebUI.sh [-test|-delete]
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
    echo "=== [19 Re-apply & Rollout Restart Completed Successfully] ==="
  else
    echo "=== [19 Installation Finished Successfully] ==="
  fi
}

do_test() {
  WEBUI_PODS=$(kubectl get pods -n open-webui -l app=open-webui --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
  if [ "$WEBUI_PODS" -gt 0 ]; then
    echo "[OK] Open-WebUI Running Pods: $WEBUI_PODS"
  else
    fail_exit "[FAIL] Open-WebUI pods are not running"
  fi

  WEBUI_IP=$(kubectl get svc -n open-webui open-webui-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
  if [ -z "$WEBUI_IP" ]; then
    fail_exit "[FAIL] Open-WebUI service IP not found in namespace open-webui"
  fi
  WEBUI_HEALTH=$(curl -s --max-time 5 "http://${WEBUI_IP}:8080/health" 2>/dev/null || echo "failed")
  if echo "$WEBUI_HEALTH" | grep -q "true\|ok"; then
    echo "[OK] Open-WebUI /health: $WEBUI_HEALTH"
  else
    fail_exit "[FAIL] Open-WebUI /health check failed: $WEBUI_HEALTH"
  fi

  # Verify direct connection from Open-WebUI pod to llama.cpp Reranker (NetworkPolicy + DNS + Service)
  WEBUI_POD=$(kubectl get pods -n open-webui --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -n "$WEBUI_POD" ]; then
    RERANK_CHECK=$(kubectl exec -n open-webui "$WEBUI_POD" -- sh -c \
      'curl -s --max-time 5 http://llamacpp-reranker-svc.llamacpp-rocm.svc:8081/health 2>/dev/null || python3 -c "import urllib.request; print(urllib.request.urlopen(\"http://llamacpp-reranker-svc.llamacpp-rocm.svc:8081/health\", timeout=5).read().decode())" 2>/dev/null' \
      || echo "failed")
    if echo "$RERANK_CHECK" | grep -q "ok\|status"; then
      echo "[OK] Open-WebUI -> llama.cpp Reranker direct connection: $RERANK_CHECK"
    else
      fail_exit "[FAIL] Open-WebUI -> llama.cpp Reranker direct connection failed: $RERANK_CHECK"
    fi
  fi

  INGRESS_WEBUI=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: open-webui.192.168.1.3.sslip.io" --max-time 5 "http://127.0.0.1:80" || echo "000")
  if [ "$INGRESS_WEBUI" = "000" ]; then
    fail_exit "[FAIL] Ingress HTTP Route (open-webui.192.168.1.3.sslip.io) unreachable"
  else
    echo "[OK] Ingress HTTP Route (open-webui.192.168.1.3.sslip.io): HTTP $INGRESS_WEBUI"
  fi
  echo "=== [19 Verification Completed Successfully] ==="
}

do_delete() {
  kubectl delete ns open-webui --ignore-not-found
  kubectl delete -f "$HOME/19-Open-WebUI" --ignore-not-found
  echo "=== [19 Deletion Completed Successfully] ==="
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
