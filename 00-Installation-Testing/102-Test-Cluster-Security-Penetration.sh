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
echo " [102] Cluster Security Audit, Penetration & Live Falco eBPF Verification"
echo " Scope: RBAC, PSS/SecurityContext, ESO Secrets, Negative Auth, NetPol, Falco"
echo "================================================================================"

check_cluster

TEST_POD_NAME="sec-pentest-$(date +%s)"
cleanup() {
  kubectl delete pod "$TEST_POD_NAME" --grace-period=0 --force >/dev/null 2>&1 || true
}
trap cleanup EXIT

LITELLM_API_KEY="${LITELLM_API_KEY:-$(kubectl get secret -n litellm my-litellm-postgres-config -o jsonpath='{.data.master-key}' 2>/dev/null | base64 -d 2>/dev/null || echo '')}"
LITELLM_IP=$(kubectl get svc -n litellm litellm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || kubectl get svc -n litellm litellm -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
CRISPASR_IP=$(kubectl get svc -n crispasr crispasr-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
LLAMA_IP=$(kubectl get svc -n llamacpp-rocm llamacpp-rocm-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")

# 1. RBAC Least-Privilege & ServiceAccount Token Isolation
echo ""
echo "=== 1. RBAC Least-Privilege & ServiceAccount Token Isolation ==="
WILDCARD_ROLES=$(kubectl get clusterrolebindings -o json | python3 -c '
import sys, json
data = json.load(sys.stdin)
dangerous = []
for item in data.get("items", []):
    role_ref = item.get("roleRef", {}).get("name", "")
    if role_ref in ("cluster-admin", "admin", "edit"):
        for subj in item.get("subjects", []):
            if subj.get("name") == "default" or subj.get("name") == "system:anonymous":
                ns = subj.get("namespace", "cluster")
                name = subj.get("name", "")
                dangerous.append(f"{ns}:{name}->{role_ref}")
print(", ".join(dangerous) if dangerous else "none")
')

if [ "$WILDCARD_ROLES" = "none" ]; then
  log_pass "RBAC Audit: Zero default/anonymous ServiceAccounts bound to cluster-admin/admin/edit."
else
  log_fail "RBAC Violation: Dangerous bindings detected: $WILDCARD_ROLES"
fi

# Deploy ephemeral sandbox pod for Token Isolation, NetworkPolicy, and Falco tests
log_info "Deploying unprivileged sandbox pod ($TEST_POD_NAME) in default namespace..."
kubectl run "$TEST_POD_NAME" --image=curlimages/curl --restart=Never --command -- sleep 120 >/dev/null 2>&1
if ! kubectl wait --for=condition=Ready pod/"$TEST_POD_NAME" --timeout=45s >/dev/null 2>&1; then
  fail_exit "Sandbox pod $TEST_POD_NAME failed to become Ready."
fi

K8S_API_HTTP=$(kubectl exec "$TEST_POD_NAME" -- sh -c \
  'TOKEN=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token 2>/dev/null || echo ""); curl -s -k -o /dev/null -w "%{http_code}" -H "Authorization: Bearer $TOKEN" "https://kubernetes.default.svc/api/v1/namespaces/kube-system/secrets"' 2>/dev/null || echo "000")

if [ "$K8S_API_HTTP" = "403" ] || [ "$K8S_API_HTTP" = "401" ]; then
  log_pass "Pod Token Isolation: Access to kube-system secrets rejected (HTTP $K8S_API_HTTP)."
else
  log_fail "Pod Token Isolation failed: HTTP $K8S_API_HTTP (expected 401/403)."
fi

# 2. Pod Security Standards (PSS) & SecurityContext Deep Audit
echo ""
echo "=== 2. Pod Security Standards (PSS) & SecurityContext Deep Audit ==="
PSS_REPORT=$(kubectl get pods -A -o json | python3 -c '
import sys, json
data = json.load(sys.stdin)
exempt_ns = {"kube-system", "falco", "amd-rocdxg", "juicefs", "ingress-nginx", "llamacpp-rocm", "tailscale"}
critical = []
warnings = []
for pod in data.get("items", []):
    ns = pod["metadata"]["namespace"]
    name = pod["metadata"]["name"]
    if ns in exempt_ns or name.startswith("sec-pentest-"):
        continue
    if ns == "grafana" and "node-exporter" in name:
        continue
    spec = pod.get("spec", {})
    pod_sc = spec.get("securityContext", {})
    if spec.get("hostPID"): critical.append(f"{ns}/{name} (hostPID)")
    if spec.get("hostIPC"): critical.append(f"{ns}/{name} (hostIPC)")
    if spec.get("hostNetwork"): critical.append(f"{ns}/{name} (hostNetwork)")
    for c in spec.get("containers", []):
        sc = c.get("securityContext", {})
        cname = c.get("name", "unknown")
        if sc.get("privileged"):
            critical.append(f"{ns}/{name}:{cname} (privileged)")
        if sc.get("allowPrivilegeEscalation", True) is not False:
            warnings.append(f"{ns}/{name}:{cname} (allowPrivilegeEscalation not false)")
        if not (sc.get("runAsNonRoot") or pod_sc.get("runAsNonRoot")):
            warnings.append(f"{ns}/{name}:{cname} (runAsNonRoot not set)")
print("CRIT|" + "; ".join(critical))
print("WARN|" + str(len(warnings)) + "|" + "; ".join(warnings[:5]))
')

CRIT_LINE=$(echo "$PSS_REPORT" | grep "^CRIT|" | cut -d'|' -f2-)
WARN_CNT=$(echo "$PSS_REPORT" | grep "^WARN|" | cut -d'|' -f2)
WARN_SAMPLE=$(echo "$PSS_REPORT" | grep "^WARN|" | cut -d'|' -f3-)

if [ -z "$CRIT_LINE" ]; then
  log_pass "PSS Baseline Audit: Zero app pods using privileged/hostPID/hostIPC/hostNetwork."
else
  log_fail "PSS Baseline Violation: $CRIT_LINE"
fi

if [ "${WARN_CNT:-0}" -eq 0 ]; then
  log_pass "PSS Restricted Hardening: All app containers enforce runAsNonRoot & allowPrivilegeEscalation=false."
else
  log_warn "PSS Restricted Hardening: $WARN_CNT container(s) missing strict flags (e.g., $WARN_SAMPLE)."
fi

# 3. Secrets Hygiene, ESO Sync & Plaintext Env Audit
echo ""
echo "=== 3. Secrets Hygiene, ESO Sync & Plaintext Env Audit ==="
ESO_COUNT=$(kubectl get externalsecrets -A --no-headers 2>/dev/null | wc -l || echo "0")
ESO_BAD=$(kubectl get externalsecrets -A -o json 2>/dev/null | python3 -c '
import sys, json
data = json.load(sys.stdin)
bad = []
for item in data.get("items", []):
    conds = item.get("status", {}).get("conditions", [])
    ready = any(c.get("type") == "Ready" and c.get("status") == "True" for c in conds)
    if not ready:
        meta = item.get("metadata", {})
        bad.append(meta.get("namespace", "") + "/" + meta.get("name", ""))
print(", ".join(bad))
' 2>/dev/null || echo "")

if [ "$ESO_COUNT" -ge 1 ] && [ -z "$ESO_BAD" ]; then
  log_pass "External Secrets Operator (ESO): All $ESO_COUNT ExternalSecrets are Synced/Ready."
elif [ -n "$ESO_BAD" ]; then
  log_fail "ESO Sync Failure on: $ESO_BAD"
else
  log_warn "No ExternalSecrets resources found."
fi

for sec_pair in "litellm:my-litellm-postgres-config" "open-webui:my-open-webui-postgres-config" "open-webui:my-open-webui-secret" "llamacpp-rocm:llamacpp-api-key"; do
  ns="${sec_pair%%:*}"; sname="${sec_pair#*:}"
  if kubectl get secret -n "$ns" "$sname" >/dev/null 2>&1; then
    log_pass "Secret verified: ${ns}/${sname}"
  else
    log_fail "Missing required secret: ${ns}/${sname}"
  fi
done

# Check for hardcoded plaintext passwords/keys in Pod env vars (not using secretKeyRef)
PLAINTEXT_ENV=$(kubectl get pods -A -o json | python3 -c '
import sys, json, re
data = json.load(sys.stdin)
hits = []
pat = re.compile(r"(PASSWORD|SECRET|API_KEY|MASTER_KEY|TOKEN)", re.I)
for pod in data.get("items", []):
    ns = pod["metadata"]["namespace"]
    pname = pod["metadata"]["name"]
    if ns in ("kube-system", "falco", "grafana"): continue
    for c in pod.get("spec", {}).get("containers", []):
        for e in c.get("env", []):
            if pat.search(e.get("name", "")) and "value" in e and e["value"] and "valueFrom" not in e:
                if e["value"] not in ("true", "false", "0", "1", "none"):
                    ename = e["name"]
                    hits.append(f"{ns}/{pname}:{ename}")
print(", ".join(hits[:5]))
')
if [ -z "$PLAINTEXT_ENV" ]; then
  log_pass "Plaintext Env Audit: Zero sensitive credentials hardcoded in Pod env specs."
else
  log_warn "Plaintext Env Audit: Potential hardcoded secret env vars detected: $PLAINTEXT_ENV"
fi

# 4. API Negative Authentication Pen-Test
echo ""
echo "=== 4. API Negative Authentication Pen-Test ==="
if [ -n "$LITELLM_IP" ]; then
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -H "Authorization: Bearer invalid-hacker-token-9999" "http://${LITELLM_IP}:4000/v1/models" || echo "000")
  if [[ "$CODE" =~ ^(401|403)$ ]]; then
    log_pass "LiteLLM Invalid Token Rejected: HTTP $CODE"
  else
    log_fail "LiteLLM Auth Weakness: Returned HTTP $CODE for invalid token."
  fi
fi

if [ -n "$CRISPASR_IP" ]; then
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://${CRISPASR_IP}:8000/v1/models" || echo "000")
  if [[ "$CODE" =~ ^(401|403)$ ]]; then
    log_pass "CrispASR Missing API Key Rejected: HTTP $CODE"
  else
    log_fail "CrispASR Auth Weakness: Returned HTTP $CODE without API key."
  fi
fi

if [ -n "$LLAMA_IP" ]; then
  CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -H "Authorization: Bearer wrong-token" "http://${LLAMA_IP}:8080/v1/models" || echo "000")
  if [[ "$CODE" =~ ^(401|403)$ ]]; then
    log_pass "llama.cpp Invalid Token Rejected: HTTP $CODE"
  else
    log_warn "llama.cpp Auth Endpoint returned HTTP $CODE (verify --api-key enforcement)."
  fi
fi

# 5. NetworkPolicy Zero-Trust Lateral Movement Test
echo ""
echo "=== 5. NetworkPolicy Zero-Trust Lateral Movement Pen-Test ==="
BLOCK_LLAMA=$(kubectl exec "$TEST_POD_NAME" -- curl -s -m 3 "http://llamacpp-rocm-svc.llamacpp-rocm.svc:8080/health" 2>&1 || echo "blocked_timeout")
if echo "$BLOCK_LLAMA" | grep -qi "timeout\|timed out\|refused\|blocked\|could not"; then
  log_pass "NetworkPolicy: Lateral access default -> llamacpp-rocm:8080 BLOCKED."
else
  log_fail "NetworkPolicy Violation: default pod reached llamacpp-rocm:8080 ($BLOCK_LLAMA)"
fi

BLOCK_PG=$(kubectl exec "$TEST_POD_NAME" -- sh -c 'curl -s -m 3 telnet://litellm-postgres-rw.litellm.svc:5432 2>&1' || echo "blocked_timeout")
if echo "$BLOCK_PG" | grep -qi "timeout\|timed out\|refused\|blocked\|failed\|could not"; then
  log_pass "NetworkPolicy: Lateral access default -> litellm-postgres:5432 BLOCKED."
else
  log_fail "NetworkPolicy Violation: default pod reached PostgreSQL:5432 ($BLOCK_PG)"
fi

# 6. Strict API Fuzzing (SQLi) & Path Traversal Defense
echo ""
echo "=== 6. Strict API Fuzzing (SQLi) & Path Traversal Defense ==="
if [ -n "$LITELLM_IP" ]; then
  SQLI_RES=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 \
    -H "Authorization: Bearer ${LITELLM_API_KEY}" -H "Content-Type: application/json" \
    -d '{"model": "default'\'' OR 1=1 --", "messages": [{"role": "user", "content": "ping"}]}' \
    "http://${LITELLM_IP}:4000/v1/chat/completions" 2>/dev/null || echo "000")
  # Strict: 500 is an unhandled server error and MUST fail
  if [[ "$SQLI_RES" =~ ^(400|403|404|422)$ ]]; then
    log_pass "LiteLLM SQLi Fuzzing cleanly rejected: HTTP $SQLI_RES (No 500 panic)."
  else
    log_fail "LiteLLM SQLi Fuzzing improper handling: HTTP $SQLI_RES (500/200 indicates weakness)."
  fi
fi

TRAVERSAL_RES=$(curl -s --path-as-is --max-time 5 -H "Host: open-webui.192.168.1.3.sslip.io" "http://127.0.0.1:80/../../../../etc/passwd" 2>/dev/null || echo "")
if ! echo "$TRAVERSAL_RES" | grep -q "root:x:0:0"; then
  log_pass "Ingress Path Traversal Defense: /etc/passwd access prevented."
else
  log_fail "Ingress Path Traversal CRITICAL: /etc/passwd content leaked!"
fi

# 7. Falco eBPF Live Threat Detection (Active Trigger + Log Verification)
echo ""
echo "=== 7. Falco eBPF Runtime Sensor Live Trigger Verification ==="
FALCO_READY=$(kubectl get daemonset -n falco falco -o jsonpath='{.status.numberReady}' 2>/dev/null || echo "0")
SIDEKICK_READY=$(kubectl get pods -n falco -l app.kubernetes.io/name=falcosidekick --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l || echo "0")

if [ "${FALCO_READY:-0}" -ge 1 ] && [ "${SIDEKICK_READY:-0}" -ge 1 ]; then
  log_pass "Falco Sensor & Falcosidekick Active (Falco=$FALCO_READY, Sidekick=$SIDEKICK_READY)."
  log_info "Triggering controlled Falco alert inside sandbox pod (reading /etc/shadow)..."
  kubectl exec "$TEST_POD_NAME" -- sh -c 'cat /etc/shadow >/dev/null 2>&1 || head -n 1 /etc/passwd >/dev/null 2>&1' || true
  sleep 3
  FALCO_HIT=$(kubectl logs -n falco -l app.kubernetes.io/name=falco --since=30s 2>/dev/null | grep -iE "$TEST_POD_NAME|shadow|sensitive" | head -n 1 || echo "")
  if [ -n "$FALCO_HIT" ]; then
    log_pass "Falco Live Detection Confirmed: Alert captured in eBPF logs."
  else
    log_warn "Falco did not log an alert for $TEST_POD_NAME within 30s (verify rule 'Read sensitive file untrusted' is enabled)."
  fi
else
  log_fail "Falco runtime security sensor not ready (Falco=$FALCO_READY, Sidekick=$SIDEKICK_READY)."
fi

print_summary "[102] Cluster Security Audit & Penetration Test"
