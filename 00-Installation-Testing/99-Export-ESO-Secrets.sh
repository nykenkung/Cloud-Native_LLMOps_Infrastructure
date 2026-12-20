#!/usr/bin/env bash
# ================================================================================
#  [99] Export Consolidated ESO Secrets (JSON -> ~/My-CISC4900-ESO.json)
# ================================================================================
set -euo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  cat <<'EOF'
Usage: 99-Export-ESO-Secrets.sh [gcp-secret-name]

Export ESO-managed Kubernetes Secrets as a consolidated JSON payload,
display the JSON output, and save directly to ~/My-CISC4900-ESO.json
EOF
  exit 0
fi

SECRET_NAME="${1:-my-cisc4900-eso}"

for cmd in kubectl python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "[FAIL] $cmd is not installed." >&2
    exit 1
  fi
done

if ! kubectl get nodes >/dev/null 2>&1; then
  echo "[FAIL] Cannot connect to Kubernetes cluster (KUBECONFIG=${KUBECONFIG:-unset})." >&2
  exit 1
fi

python3 - "$SECRET_NAME" <<'PYEOF'
import base64
import json
import os
import subprocess
import sys

gcp_secret_name = sys.argv[1]

CANONICAL_SOURCES = [
    ("tailscale_client_id", [("tailscale", "my-tailscale-secret", "client_id")]),
    ("tailscale_client_secret", [("tailscale", "my-tailscale-secret", "client_secret")]),

    ("cf_account_id", [("external-secrets", "my-cloudflare-kv-secret", "MY_ACCOUNT_ID")]),
    ("cf_kv_namespace_id", [("external-secrets", "my-cloudflare-kv-secret", "MY_KV_NAMESPACE_ID")]),
    ("cf_api_token", [("external-secrets", "my-cloudflare-kv-secret", "MY_API_TOKEN")]),
    ("cf_tunnel_id", [("cloudflare-kv", "my-cloudflare-tunnel-secret", "CLOUDFLARE_TUNNEL_ID")]),

    ("juicefs_username", [("kube-system", "my-cloudflare-juicefs-secret", "username")]),
    ("juicefs_password", [("kube-system", "my-cloudflare-juicefs-secret", "password")]),
    ("juicefs_name", [("kube-system", "my-cloudflare-juicefs-secret", "name")]),
    ("juicefs_metaurl", [("kube-system", "my-cloudflare-juicefs-secret", "metaurl")]),
    ("juicefs_storage", [("kube-system", "my-cloudflare-juicefs-secret", "storage")]),
    ("juicefs_bucket", [("kube-system", "my-cloudflare-juicefs-secret", "bucket")]),
    ("juicefs_access_key", [("kube-system", "my-cloudflare-juicefs-secret", "access-key")]),
    ("juicefs_secret_key", [("kube-system", "my-cloudflare-juicefs-secret", "secret-key")]),

    ("argocd_admin_password", [("argocd", "argocd-secret", "admin.password")]),

    ("falco_username", [("falco", "my-falco-secret", "username")]),
    ("falco_password", [("falco", "my-falco-secret", "password")]),

    ("grafana_username", [("grafana", "my-grafana-secret", "admin-user")]),
    ("grafana_password", [("grafana", "my-grafana-secret", "admin-password")]),

    ("llamacpp_api_key", [("llamacpp-rocm", "my-llamacpp-secret", "api-key")]),

    ("litellm_username", [("litellm", "my-litellm-postgres-secret", "username")]),
    ("litellm_password", [("litellm", "my-litellm-postgres-secret", "password")]),
    ("litellm_database_url", [("litellm", "my-litellm-postgres-secret", "database-url")]),
    ("litellm_master_key", [("litellm", "my-litellm-postgres-secret", "master-key")]),
    ("litellm_crispasr_api_key", [("litellm", "my-litellm-crispasr-secret", "api-key")]),

    ("openwebui_openai_api_keys", [("open-webui", "my-open-webui-secret", "OPENAI_API_KEYS")]),
    ("openwebui_secret_key", [("open-webui", "my-open-webui-secret", "WEBUI_SECRET_KEY")]),
    ("openwebui_pgvector_db_url", [("open-webui", "my-open-webui-secret", "PGVECTOR_DB_URL")]),
    ("openwebui_audio_stt_api_key", [("open-webui", "my-open-webui-secret", "AUDIO_STT_OPENAI_API_KEY")]),
    ("openwebui_audio_tts_api_key", [("open-webui", "my-open-webui-secret", "AUDIO_TTS_OPENAI_API_KEY")]),
    ("openwebui_reranker_api_key", [("open-webui", "my-open-webui-secret", "RAG_EXTERNAL_RERANKER_API_KEY")]),
    ("openwebui_admin_email", [("open-webui", "my-open-webui-secret", "WEBUI_ADMIN_EMAIL")]),
    ("openwebui_admin_password", [("open-webui", "my-open-webui-secret", "WEBUI_ADMIN_PASSWORD")]),
    ("openwebui_admin_name", [("open-webui", "my-open-webui-secret", "WEBUI_ADMIN_NAME")]),
    ("openwebui_db_username", [("open-webui", "my-open-webui-postgres-secret", "username")]),
    ("openwebui_db_password", [("open-webui", "my-open-webui-postgres-secret", "password")]),
    ("openwebui_db_url", [("open-webui", "my-open-webui-postgres-secret", "DATABASE_URL")]),

    ("searxng_secret_key", [("searxng", "my-searxng-secret", "secret-key")]),

    ("crispasr_api_key", [("crispasr", "my-crispasr-secret", "api-key")]),
    ("crispasr_ingress_auth", [("crispasr", "my-crispasr-secret", "auth")]),

    ("comfyui_admin_username", [("comfyui", "my-comfyui-secret", "MULTIUSER_ADMIN_USERNAME")]),
    ("comfyui_admin_password", [("comfyui", "my-comfyui-secret", "MULTIUSER_ADMIN_PASSWORD")]),
    ("comfyui_secret_key", [("comfyui", "my-comfyui-secret", "MULTIUSER_SECRET_KEY")]),
    ("comfyui_api_token", [("comfyui", "my-comfyui-secret", "MULTIUSER_API_TOKEN"), ("open-webui", "my-open-webui-secret", "COMFYUI_API_KEY")]),
    ("comfyui_db_username", [("comfyui", "my-comfyui-postgres-secret", "username")]),
    ("comfyui_db_password", [("comfyui", "my-comfyui-postgres-secret", "password")]),
    ("comfyui_db_url", [("comfyui", "my-comfyui-postgres-secret", "DATABASE_URL")]),

    ("hermes_username", [("hermes-agent", "my-hermes-secret", "DASHBOARD_USER")]),
    ("hermes_password", [("hermes-agent", "my-hermes-secret", "DASHBOARD_PASSWORD")]),
    ("hermes_dashboard_secret", [("hermes-agent", "my-hermes-secret", "DASHBOARD_SECRET")]),
    ("hermes_litellm_api_key", [("hermes-agent", "my-hermes-secret", "LITELLM_API_KEY")]),
    ("hermes_api_key", [("hermes-agent", "my-hermes-secret", "API_SERVER_KEY")]),
]

secret_cache = {}

def get_secret_data(ns, name):
    key = (ns, name)
    if key not in secret_cache:
        res = subprocess.run(
            ["kubectl", "get", "secret", name, "-n", ns, "-o", "json"],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            secret_cache[key] = None
        else:
            raw = json.loads(res.stdout).get("data") or {}
            secret_cache[key] = {
                k: base64.b64decode(v).decode("utf-8", errors="replace")
                for k, v in raw.items()
            }
    return secret_cache[key]


print(f"""================================================================================
 [99] Exporting ESO Secrets for '{gcp_secret_name}'
================================================================================""", file=sys.stderr, flush=True)

result = {}
missing_map = {}  # prop_name -> source description

# Collect from canonical K8s secret sources
for prop_name, candidates in CANONICAL_SOURCES:
    value = None
    for ns, sec_name, key_name in candidates:
        data = get_secret_data(ns, sec_name)
        if data is not None and key_name in data and data[key_name] != "":
            value = data[key_name]
            break
    if value is None and prop_name in ("falco_username", "falco_password"):
        falco_data = get_secret_data("falco", "my-falco-secret")
        if falco_data and ":" in falco_data.get("FALCOSIDEKICK_UI_USER", ""):
            u, p = falco_data["FALCOSIDEKICK_UI_USER"].split(":", 1)
            value = u if prop_name == "falco_username" else p
    if value is not None:
        result[prop_name] = value
    else:
        ns, sec, key = candidates[0]
        missing_map[prop_name] = f"{ns}/{sec}[{key}]"

# Scan ALL ExternalSecrets referencing gcp_secret_name (including unsynced ones)
es_res = subprocess.run(
    ["kubectl", "get", "externalsecret", "-A", "-o", "json"],
    capture_output=True,
    text=True,
)
eso_expected_props = set()
unhealthy_es = []
if es_res.returncode == 0:
    for es in json.loads(es_res.stdout).get("items", []):
        ns = es.get("metadata", {}).get("namespace", "")
        es_name = es.get("metadata", {}).get("name", "")
        spec = es.get("spec", {})
        target_name = spec.get("target", {}).get("name") or es_name
        conds = es.get("status", {}).get("conditions") or []
        ready_cond = next((c for c in conds if c.get("type") == "Ready"), None)
        if not ready_cond or ready_cond.get("status") != "True":
            reason = (ready_cond or {}).get("reason", "Unknown")
            unhealthy_es.append(f"{ns}/{es_name} ({reason})")
        for entry in spec.get("data") or []:
            remote_ref = entry.get("remoteRef") or {}
            prop = remote_ref.get("property")
            sec_key = entry.get("secretKey")
            if remote_ref.get("key") != gcp_secret_name or not prop or not sec_key:
                continue
            eso_expected_props.add(prop)
            if prop in result:
                continue
            data = get_secret_data(ns, target_name)
            if data is not None and sec_key in data and data[sec_key] != "":
                result[prop] = data[sec_key]
                missing_map.pop(prop, None)
            elif prop not in missing_map:
                missing_map[prop] = f"{ns}/{target_name}[{sec_key}] (ExternalSecret: {es_name})"

if not result:
    print(f"[FAIL] No ESO secrets found in Kubernetes for '{gcp_secret_name}'.", file=sys.stderr)
    sys.exit(1)

out_file = os.path.expanduser("~/My-CISC4900-ESO.json")
try:
    with open(out_file, "w", encoding="utf-8") as f:
        json.dump(result, f, indent=2, ensure_ascii=False)
    os.chmod(out_file, 0o600)
except Exception as e:
    print(f"[WARN] Failed writing to {out_file}: {e}", file=sys.stderr)

print(json.dumps(result, indent=2, ensure_ascii=False), flush=True)

if missing_map:
    print(f"\n[WARN] Missing {len(missing_map)} external/unsynced ESO key(s):", file=sys.stderr)
    for prop, src in missing_map.items():
        print(f"  - {prop} ({src})", file=sys.stderr)

if unhealthy_es:
    print(f"\n[WARN] {len(unhealthy_es)} ExternalSecret(s) not Ready=True:", file=sys.stderr)
    for item in unhealthy_es:
        print(f"  - {item}", file=sys.stderr)

print(f"""
================================================================================
 [99] Successfully exported {len(result)} secret keys to "~/My-CISC4900-ESO.json"
      (Cluster ExternalSecrets checked: {len(eso_expected_props)} referenced properties)
 Next Steps: Upload to Google Cloud Secret Manager
================================================================================
 1. Open: https://console.cloud.google.com/security/secret-manager/secrets
 2. Click "Create secret", set Name to: {gcp_secret_name}
    (If '{gcp_secret_name}' already exists, open it and click "New version".)
 3. Upload "My-CISC4900-ESO.json" on Google Cloud Secret Manager, or
    copy the JSON output above (including the enclosing {{ }} braces)
    and paste it into "Secret value"
 4. Click "Create secret" / "Add new version".
    * Tip: Disable or destroy older version to avoid excess Google Free Tier limit
      (<= 6 active secret versions).
================================================================================""", file=sys.stderr, flush=True)
PYEOF