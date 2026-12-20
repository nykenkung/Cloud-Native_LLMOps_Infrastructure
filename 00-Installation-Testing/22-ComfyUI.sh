#!/usr/bin/env bash
# ================================================================================
#  [22] ComfyUI ROCm Diffusion Studio (Z-Image-Turbo INT8-ConvRot + LTX-2.5 T2V/I2V)
#  AMD ROCm DXG Accelerated Image & Video Generation + Open-WebUI Backend
#
#  Usage: ./22-ComfyUI.sh [-test|-delete]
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
  if kubectl get deploy comfyui-deploy -n comfyui >/dev/null 2>&1; then
    already_installed=1
  fi

  for f in "$HOME/22-ComfyUI"/*.yaml; do
    [ -e "$f" ] && kubectl apply -f "$f"
  done

  if [ "$already_installed" -eq 1 ]; then
    kubectl get externalsecret -n comfyui --no-headers 2>/dev/null | awk '{print $1}' | while read -r name; do
      if [ -n "$name" ]; then
        kubectl annotate externalsecret "$name" -n comfyui force-sync="$(date +%s)" --overwrite >/dev/null
      fi
    done
    kubectl rollout restart deploy/comfyui-deploy -n comfyui 2>/dev/null || true
    echo "=== [22] ComfyUI Re-apply & Rollout Restart Completed Successfully ==="
  else
    echo "=== [22] ComfyUI Installation Finished Successfully ==="
  fi
}

do_test() {
  local COMFY_PODS COMFY_IP STATS_RES API_TOKEN_CHECK PG_CHECK INGRESS_COMFY ES_READY

  COMFY_PODS=$(kubectl get pods -n comfyui -l app=comfyui --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$COMFY_PODS" -gt 0 ] && ok_msg "ComfyUI Running Pods: $COMFY_PODS" || fail_exit "ComfyUI pods are not Running"

  local SA_NAME
  SA_NAME=$(kubectl get deploy comfyui-deploy -n comfyui -o jsonpath='{.spec.template.spec.serviceAccountName}' 2>/dev/null || true)
  [ "$SA_NAME" = "comfyui-gpu-proxy-sa" ] && ok_msg "GPU Proxy ServiceAccount bound: $SA_NAME" || fail_exit "Expected serviceAccountName=comfyui-gpu-proxy-sa, got '${SA_NAME:-default}'"

  ES_READY=$(kubectl get externalsecret my-comfyui-eso -n comfyui -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$ES_READY" = "True" ] && ok_msg "ExternalSecret my-comfyui-eso Ready=True" || warn_msg "ExternalSecret my-comfyui-eso Ready=${ES_READY:-Unknown}"

  COMFY_IP=$(kubectl get svc -n comfyui comfyui-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  [ -n "$COMFY_IP" ] || fail_exit "comfyui-svc not found"

  STATS_RES=$(curl -s --max-time 15 "http://${COMFY_IP}:8188/system_stats" 2>/dev/null || echo "failed")
  if echo "$STATS_RES" | grep -q "comfyui_version\|devices"; then
    ok_msg "ComfyUI /system_stats Check: $(echo "$STATS_RES" | tr -d '\n' | cut -c1-180)"
  else
    fail_exit "ComfyUI /system_stats Check: $STATS_RES"
  fi

  API_TOKEN_CHECK=$(kubectl get secret -n comfyui my-comfyui-secret -o jsonpath='{.data.MULTIUSER_API_TOKEN}' 2>/dev/null || echo "")
  [ -n "$API_TOKEN_CHECK" ] && ok_msg "ComfyUI Secret (my-comfyui-secret[MULTIUSER_API_TOKEN]) Present" || fail_exit "ComfyUI Secret missing"

  PG_CHECK=$(kubectl get cluster -n comfyui comfyui-postgres -o jsonpath='{.status.readyInstances}' 2>/dev/null || echo "0")
  [ "${PG_CHECK:-0}" -ge 1 ] && ok_msg "ComfyUI PostgreSQL Cluster Ready: ${PG_CHECK}/1" || fail_exit "ComfyUI PostgreSQL Cluster not Ready"

  INGRESS_COMFY="000"
  for _ in $(seq 1 10); do
    INGRESS_COMFY=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: comfyui.192.168.1.3.sslip.io" --max-time 5 "http://127.0.0.1:80/system_stats" || echo "000")
    [[ "$INGRESS_COMFY" =~ ^(200|302|401)$ ]] && break
    sleep 1
  done
  [[ "$INGRESS_COMFY" =~ ^(200|302|401)$ ]] && ok_msg "Ingress HTTP Route Reachable: HTTP $INGRESS_COMFY" || fail_exit "Ingress HTTP Route failed: HTTP $INGRESS_COMFY"

  echo "Optional ComfyUI Probes:"
  soft_probe "EndpointSlice Ready" \
    "kubectl get endpointslice -n comfyui -l kubernetes.io/service-name=comfyui-svc -o json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); ips=[a for i in d.get(\"items\",[]) for e in i.get(\"endpoints\",[]) if (e.get(\"conditions\") or {}).get(\"ready\") is True for a in e.get(\"addresses\",[])]; print(\" \".join(dict.fromkeys(ips)))'"
  soft_probe "UNETLoader Nodes" \
    "curl -fsS --max-time 10 \"http://${COMFY_IP}:8188/object_info/UNETLoader\" | grep -q 'UNETLoader' && echo \"available\""
  soft_probe "GPU Reverse Proxy Metrics (:9189/metrics)" \
    "kubectl exec -n comfyui deploy/comfyui-deploy -c gpu-proxy -- python3 -c 'import urllib.request; print(urllib.request.urlopen(\"http://127.0.0.1:9189/metrics\", timeout=4).read().decode().splitlines()[2])'"
  soft_probe "Host /opt/models Symlink Check" \
    "test -d /opt/models && echo \"mounted\""

  echo "=== [22] ComfyUI Verification Completed Successfully ==="
}

do_delete() {
  for f in "$HOME/22-ComfyUI"/*.yaml; do
    [ -e "$f" ] && kubectl delete -f "$f" --ignore-not-found
  done
  kubectl delete ns comfyui --ignore-not-found
  sudo rm -f /opt/comfyui/venv/.ready_rocm_comfyui_v1 /opt/comfyui/venv/.ready_multiuser_v1
  echo "=== [22] ComfyUI Deletion Completed Successfully ==="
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