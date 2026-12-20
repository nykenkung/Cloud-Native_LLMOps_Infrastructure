#!/usr/bin/env bash
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

log_pass() { echo -e "[PASS] $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
log_warn() { echo -e "[WARN] $1"; WARN_COUNT=$((WARN_COUNT + 1)); }
log_fail() { echo -e "[FAIL] $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
log_info() { echo -e "[INFO] $1"; }
fail_exit() { echo -e "[FAIL] $1"; exit 1; }

print_summary() {
  local title="$1"
  echo ""
  echo "================================================================================"
  echo " Summary: $title"
  echo " Passed: $PASS_COUNT | Warnings: $WARN_COUNT | Failed: $FAIL_COUNT"
  echo "================================================================================"
  if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
  fi
}

check_cluster() {
  if ! kubectl get nodes >/dev/null 2>&1; then
    fail_exit "Cannot connect to Kubernetes cluster via KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
  fi
}

echo "================================================================================"
echo " [107] Storage CSI POSIX I/O, CNPG WAL Archiving & Live Pod Failover SLA"
echo " Scope: Real JuiceFS Read/Write/MD5, CNPG HA/WAL Audit & Self-Healing Chaos Test"
echo "================================================================================"

check_cluster

IO_POD="jfs-io-bench-$(date +%s)"
CHAOS_DEPLOY="chaos-selfheal-$(date +%s)"

cleanup() {
  kubectl delete pod -n llamacpp-rocm "$IO_POD" --grace-period=0 --force >/dev/null 2>&1 || true
  kubectl delete deployment "$CHAOS_DEPLOY" --grace-period=0 --force >/dev/null 2>&1 || true
}
trap cleanup EXIT

# 1. JuiceFS CSI & Real POSIX I/O + MD5 Integrity Test
echo ""
echo "=== 1. JuiceFS CSI Status & Live POSIX I/O + Checksum Integrity ==="
if kubectl get sc cloudflare-juicefs-sc >/dev/null 2>&1; then
  log_pass "StorageClass 'cloudflare-juicefs-sc' present."
else
  log_fail "StorageClass 'cloudflare-juicefs-sc' missing."
fi

JFS_PODS=$(kubectl get pods -A -l app.kubernetes.io/name=juicefs-csi-driver --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l || echo "0")
if [ "$JFS_PODS" -gt 0 ]; then
  log_pass "JuiceFS CSI Driver active ($JFS_PODS Running pod(s))."
else
  log_fail "JuiceFS CSI Driver pods not Running."
fi

LLAMA_PVC=$(kubectl get pvc -n llamacpp-rocm llamacpp-model-pvc -o jsonpath='{.status.phase}' 2>/dev/null || echo "None")
if [ "$LLAMA_PVC" = "Bound" ]; then
  log_pass "JuiceFS RWX PVC 'llamacpp-model-pvc' is Bound."
  log_info "Running live 32MB POSIX write/sync/read + MD5 integrity check on JuiceFS PVC..."
  kubectl apply -n llamacpp-rocm -f - >/dev/null 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${IO_POD}
spec:
  restartPolicy: Never
  containers:
  - name: io
    image: busybox:1.36
    command: ["sh", "-c", "sleep 60"]
    volumeMounts:
    - name: models
      mountPath: /mnt/jfs
  volumes:
  - name: models
    persistentVolumeClaim:
      claimName: llamacpp-model-pvc
EOF
  if kubectl wait -n llamacpp-rocm --for=condition=Ready pod/"$IO_POD" --timeout=90s >/dev/null 2>&1; then
    IO_RES=$(kubectl exec -n llamacpp-rocm "$IO_POD" -- sh -c '
      F="/mnt/jfs/.io-bench-$$.tmp"
      dd if=/dev/urandom of="$F" bs=1M count=32 conv=fsync 2>&1 | tail -n 1
      H1=$(md5sum "$F" | awk "{print \$1}")
      sync
      H2=$(md5sum "$F" | awk "{print \$1}")
      rm -f "$F"
      [ "$H1" = "$H2" ] && echo "MD5_OK:$H1" || echo "MD5_MISMATCH"
    ' 2>/dev/null || echo "IO_ERR")
    if echo "$IO_RES" | grep -q "MD5_OK"; then
      log_pass "JuiceFS Live POSIX 32MB I/O & MD5 Integrity Verified ($(echo "$IO_RES" | head -n 1))."
    else
      log_fail "JuiceFS Live POSIX I/O failed: $IO_RES"
    fi
  else
    log_fail "Ephemeral JuiceFS I/O test pod failed to mount PVC within 90s."
  fi
else
  log_fail "JuiceFS PVC 'llamacpp-model-pvc' is not Bound ($LLAMA_PVC)."
fi

# 2. CloudNativePG HA Status & WAL Archiver Audit
echo ""
echo "=== 2. CloudNativePG Enterprise Clusters & WAL Archiving Audit ==="
for pair in "kube-system:cloudflare-juicefs-postgres" "litellm:litellm-postgres" "open-webui:open-webui-postgres" "comfyui:comfyui-postgres"; do
  ns="${pair%%:*}"; cname="${pair#*:}"
  PHASE=$(kubectl get cluster -n "$ns" "$cname" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Missing")
  READY=$(kubectl get cluster -n "$ns" "$cname" -o jsonpath='{.status.readyInstances}' 2>/dev/null || echo "0")
  INST=$(kubectl get cluster -n "$ns" "$cname" -o jsonpath='{.status.instances}' 2>/dev/null || echo "0")
  if [ "${READY:-0}" -ge 1 ]; then
    log_pass "CNPG ${ns}/${cname}: ${PHASE} (${READY}/${INST} ready)."
  else
    log_fail "CNPG ${ns}/${cname} not ready: ${PHASE} (${READY}/${INST})."
  fi
done

PG_POD=$(kubectl get pods -n open-webui -l cnpg.io/cluster=open-webui-postgres,role=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "open-webui-postgres-1")
if kubectl get pod -n open-webui "$PG_POD" >/dev/null 2>&1; then
  WAL_FAILS=$(kubectl exec -n open-webui "$PG_POD" -c postgres -- psql -U postgres -tAc "SELECT failed_count FROM pg_stat_archiver;" 2>/dev/null | tr -d ' ' || echo "")
  if [ -n "$WAL_FAILS" ] && [ "$WAL_FAILS" -eq 0 ]; then
    log_pass "PostgreSQL WAL Archiver (open-webui-postgres): 0 failed archive attempts."
  elif [ -n "$WAL_FAILS" ]; then
    log_warn "PostgreSQL WAL Archiver reported $WAL_FAILS failed archive attempt(s)."
  fi
fi

# 3. Real Chaos / Pod Self-Healing Recovery SLA Test
echo ""
echo "=== 3. Live Kubernetes Pod Self-Healing Recovery SLA Test (< 30s) ==="
kubectl create deployment "$CHAOS_DEPLOY" --image=busybox:1.36 --replicas=1 -- sh -c "sleep 3600" >/dev/null 2>&1
if kubectl rollout status deployment/"$CHAOS_DEPLOY" --timeout=45s >/dev/null 2>&1; then
  ORIG_POD=$(kubectl get pods -l app="$CHAOS_DEPLOY" -o jsonpath='{.items[0].metadata.name}')
  T0=$(date +%s)
  kubectl delete pod "$ORIG_POD" --grace-period=0 --force >/dev/null 2>&1 || true
  if kubectl rollout status deployment/"$CHAOS_DEPLOY" --timeout=30s >/dev/null 2>&1; then
    T1=$(date +%s)
    RECOVERY_S=$((T1 - T0))
    NEW_POD=$(kubectl get pods -l app="$CHAOS_DEPLOY" -o jsonpath='{.items[0].metadata.name}')
    if [ "$NEW_POD" != "$ORIG_POD" ]; then
      log_pass "Self-Healing Chaos Test: Killed $ORIG_POD -> Replaced by $NEW_POD in ${RECOVERY_S}s (SLA <= 30s)."
    else
      log_fail "Self-Healing Chaos Test: Pod was not replaced."
    fi
  else
    log_fail "Self-Healing Chaos Test: Replacement pod failed to recover within 30s SLA."
  fi
else
  log_fail "Could not initialize Chaos Self-Healing test deployment."
fi

# 4. Cluster-Wide Workload Health
echo ""
echo "=== 4. Cluster-Wide Pod Health Audit ==="
UNHEALTHY=$(kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded --no-headers 2>/dev/null | grep -vE "$IO_POD|$CHAOS_DEPLOY" | wc -l || echo "0")
TOTAL=$(kubectl get pods -A --no-headers 2>/dev/null | wc -l || echo "0")
if [ "$UNHEALTHY" -eq 0 ]; then
  log_pass "Cluster Workload Health: 100% healthy ($TOTAL pods Running/Succeeded)."
else
  log_fail "Cluster Workload Health: $UNHEALTHY degraded pod(s) detected."
fi

print_summary "[107] Storage CSI, Persistence & Self-Healing Benchmark"