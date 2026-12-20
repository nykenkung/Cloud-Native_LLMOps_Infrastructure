#!/usr/bin/env bash
# ================================================================================
#  [7] External Secrets Operator (ESO)
#  Kubernetes External Secrets for Zero-Trust Credential Sync (GCP WIF + OIDC)
#
#  Usage: ./07-External-Secrets-Operator.sh [-test|-delete]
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

ESO_CHART_VERSION="${ESO_CHART_VERSION:-2.15.0}"
ESO_CSS_NAME="${ESO_CSS_NAME:-gcp-secret-store}"

fail_exit() { echo -e "[FAIL] $1" >&2; exit 1; }
warn_msg()  { echo -e "[WARN] $1"; }
info_msg()  { echo -e "[INFO] $1"; }
ok_msg()    { echo -e "[OK] $1"; }

check_prereqs() {
  for cmd in kubectl helm python3; do
    command -v "$cmd" >/dev/null 2>&1 || fail_exit "$cmd is not installed."
  done
  kubectl get nodes >/dev/null 2>&1 || fail_exit "Cannot connect to Kubernetes API server."
}

validate_wif_file() {
  local wif_file="$1"
  [ -f "$wif_file" ] || return 1
  python3 - "$wif_file" <<'PYEOF'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
assert d.get("type") == "external_account"
assert d.get("audience")
assert (d.get("credential_source") or {}).get("file")
print(d["audience"])
PYEOF
}

validate_css_file() {
  local css_file="$1"
  [ -f "$css_file" ] || fail_exit "Missing ClusterSecretStore manifest: $css_file"
  python3 - "$css_file" <<'PYEOF'
import re, sys
txt = open(sys.argv[1], "r", encoding="utf-8").read()
m = re.search(r'projectID:\s*"?([^"\n]+)"?', txt)
pid = (m.group(1).strip() if m else "")
if not pid or "REPLACE" in pid.upper() or pid.startswith("<"):
    sys.exit(1)
PYEOF
}

get_ready_webhook_ips() {
  kubectl get endpointslice -n external-secrets \
    -l kubernetes.io/service-name=external-secrets-webhook -o json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
ips = []
for item in d.get("items", []):
    for ep in item.get("endpoints") or []:
        if (ep.get("conditions") or {}).get("ready") is True:
            ips.extend(ep.get("addresses") or [])
print(" ".join(dict.fromkeys(ips)))
' || true
}

wait_for_eso_ready() {
  info_msg "Waiting for ESO deployments to finish rollout..."
  for deploy in external-secrets external-secrets-webhook external-secrets-cert-controller; do
    kubectl rollout status "deploy/${deploy}" -n external-secrets --timeout=180s
  done

  info_msg "Waiting for external-secrets-webhook EndpointSlice..."
  for _ in $(seq 1 30); do
    eps="$(get_ready_webhook_ips)"
    if [ -n "$eps" ]; then
      ok_msg "Webhook EndpointSlice ready: $eps"
      return 0
    fi
    sleep 2
  done
  fail_exit "Timed out waiting for external-secrets-webhook EndpointSlice."
}

force_sync_all_es() {
  local ts count=0
  ts="$(date +%s)"
  while read -r ns name; do
    [ -n "$ns" ] && [ -n "$name" ] || continue
    kubectl annotate externalsecret "$name" -n "$ns" "force-sync=${ts}" --overwrite >/dev/null
    count=$((count + 1))
  done < <(kubectl get externalsecret -A --no-headers 2>/dev/null | awk '{print $1, $2}')
  ok_msg "Triggered force-sync on ${count} ExternalSecret(s)."
}

do_install() {
  check_prereqs
  local DIR="$HOME/07-External-Secrets-Operator"
  local wif_file="$DIR/wif-credentials.json"
  local css_file="$DIR/My-Google-Cloud-Platform-CSS.yaml"
  local already_installed=0

  helm status external-secrets -n external-secrets >/dev/null 2>&1 && already_installed=1

  echo "[1/5] Applying External Secrets Namespace..."
  kubectl apply -f "$DIR/1-External-Secrets-Namespace.yaml"

  echo "[2/5] Validating & applying GCP WIF credentials secret..."
  local wif_audience=""
  if wif_audience="$(validate_wif_file "$wif_file" 2>/dev/null)"; then
    kubectl create secret generic gcp-wif-config \
      --from-file=config="$wif_file" \
      -n external-secrets --dry-run=client -o yaml | kubectl apply -f -
    ok_msg "Secret gcp-wif-config synced (audience: ${wif_audience})."
  else
    warn_msg "$wif_file missing or invalid; WIF OIDC mount will be skipped until provided."
  fi

  echo "[3/5] Installing/upgrading External Secrets Operator (v${ESO_CHART_VERSION})..."
  helm_args=(
    upgrade --install external-secrets external-secrets/external-secrets
    -n external-secrets --create-namespace
    --version "$ESO_CHART_VERSION"
    --set installCRDs=true
  )
  if [ -n "$wif_audience" ]; then
    helm_args+=(
      --set-json 'extraVolumes=[{"name":"gcp-wif-config","secret":{"secretName":"gcp-wif-config"}},{"name":"k8s-oidc-token","projected":{"sources":[{"serviceAccountToken":{"path":"token","expirationSeconds":3600,"audience":"'"${wif_audience}"'"}}]}}]'
      --set-json 'extraVolumeMounts=[{"name":"gcp-wif-config","mountPath":"/var/run/secrets/gcp-wif","readOnly":true},{"name":"k8s-oidc-token","mountPath":"/var/run/secrets/k8s-oidc","readOnly":true}]'
      --set-json 'extraEnv=[{"name":"GOOGLE_APPLICATION_CREDENTIALS","value":"/var/run/secrets/gcp-wif/config"}]'
    )
  fi
  helm "${helm_args[@]}"

  echo "[4/5] Waiting for ESO Webhook & Controllers to become Ready..."
  wait_for_eso_ready

  echo "[5/5] Applying GCP ClusterSecretStore (${ESO_CSS_NAME})..."
  validate_css_file "$css_file" || fail_exit "Update projectID in $css_file before applying."
  kubectl apply -f "$css_file"

  if [ "$already_installed" -eq 1 ]; then
    force_sync_all_es
    kubectl rollout restart deploy -n external-secrets
    wait_for_eso_ready
  fi
  echo "=== [7] ESO Ready ==="
}

do_test() {
  check_prereqs
  local running pending ready_ips
  running=$(kubectl get pods -n external-secrets --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
  pending=$(kubectl get pods -n external-secrets --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$running" -ge 3 ] && ok_msg "ESO Running pods: $running" || fail_exit "Expected >= 3 Running ESO pods, got $running"
  [ "$pending" -eq 0 ] && ok_msg "No Pending pods in external-secrets" || warn_msg "Found $pending Pending pod(s) in external-secrets"

  ready_ips="$(get_ready_webhook_ips)"
  [ -n "$ready_ips" ] \
    && ok_msg "external-secrets-webhook has active EndpointSlice addresses: $ready_ips" \
    || fail_exit "external-secrets-webhook has no active EndpointSlice addresses"

  kubectl get secret gcp-wif-config -n external-secrets >/dev/null 2>&1 \
    && ok_msg "Secret gcp-wif-config exists" \
    || warn_msg "Secret gcp-wif-config missing"

  local css_ready
  css_ready=$(kubectl get clustersecretstore "$ESO_CSS_NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  [ "$css_ready" = "True" ] && ok_msg "ClusterSecretStore '${ESO_CSS_NAME}' is Ready=True" \
    || fail_exit "ClusterSecretStore '${ESO_CSS_NAME}' Ready=${css_ready:-Missing}"

  if kubectl get ns llamacpp-rocm >/dev/null 2>&1; then
    kubectl get secret my-llamacpp-secret -n llamacpp-rocm >/dev/null 2>&1 \
      && ok_msg "Secret llamacpp-rocm/my-llamacpp-secret exists" \
      || warn_msg "Secret llamacpp-rocm/my-llamacpp-secret missing (ServiceMonitor/KEDA will warn)"
  fi

  local bad_es
  bad_es=$(kubectl get externalsecrets -A -o json 2>/dev/null | python3 -c '
import json, sys
items = json.load(sys.stdin).get("items", [])
bad = []
for it in items:
    conds = it.get("status", {}).get("conditions") or []
    if not any(c.get("type") == "Ready" and c.get("status") == "True" for c in conds):
        m = it.get("metadata", {})
        bad.append(f"{m.get('\''namespace'\'')}/{m.get('\''name'\'')}")
print(",".join(bad))
' || true)
  [ -z "$bad_es" ] && ok_msg "All ExternalSecrets are Ready=True" || warn_msg "ExternalSecrets not Ready: $bad_es"

  echo "=== [7] Verification Completed Successfully ==="
}

do_delete() {
  kubectl delete -f "$HOME/07-External-Secrets-Operator/My-Google-Cloud-Platform-CSS.yaml" --ignore-not-found
  helm uninstall external-secrets -n external-secrets --ignore-not-found || true
  kubectl delete ns external-secrets --ignore-not-found
  echo "=== [7] Deletion Completed Successfully ==="
}

case "${1:-}" in
  "")      do_install ;;
  -test)   do_test ;;
  -delete) do_delete ;;
  *)       echo "Usage: $0 [-test|-delete]"; exit 1 ;;
esac