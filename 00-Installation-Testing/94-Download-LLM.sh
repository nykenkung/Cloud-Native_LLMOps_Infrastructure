#!/usr/bin/env bash
set -uo pipefail
# ================================================================================
#  [94] Download HuggingFace, GitHub & Civitai Models
#  Supports Direct File URLs, Full HuggingFace Repo URLs, Civitai Model URLs
# ================================================================================
# [Edit Model Download List In Below MODELS]
# Supported formats (all saved into /opt/models/<owner>__<repo>/):
#   1. Direct HuggingFace File URL (blob/main or resolve/main):
#      "https://huggingface.co/<owner>/<repo>/blob/main/<file>.gguf"
#   2. Full HuggingFace Repository Directory URL:
#      "https://huggingface.co/<owner>/<repo>"
#   3. Direct GitHub Release / Raw / Blob File URL:
#      "https://github.com/<owner>/<repo>/releases/download/<tag>/<file>"
#   4. Civitai Model Page URL (auto-resolves slug, latest/specified version & file):
#      "https://civitai.com/models/<model_id>"
#      "https://civitai.com/models/<model_id>/<slug>?modelVersionId=<ver_id>"
#      Saved into /opt/models/Civitai-<model_id>__<Model_Title>/<Model_Filename>
#   5. Direct Civitai API Download URL:
#      "https://civitai.com/api/download/models/<ver_id>#<filename>.safetensors"
# ================================================================================

MODELS=(
  "https://huggingface.co/OS-Software/Swift-Qwen4-35B-A3B-Uncensored-Heretic-GGUF/blob/main/Swift-Qwen4-35B-A3B-Uncensored-Heretic-UD-Q4_K_XL-00001-of-00002.gguf"
  "https://huggingface.co/OS-Software/Swift-Qwen4-35B-A3B-Uncensored-Heretic-GGUF/blob/main/Swift-Qwen4-35B-A3B-Uncensored-Heretic-UD-Q4_K_XL-00002-of-00002.gguf"
  "https://huggingface.co/OS-Software/Swift-Qwen4-35B-A3B-Uncensored-Heretic-GGUF/blob/main/mmproj-Qwen4-35B-A3B-BF16.gguf"

  "https://huggingface.co/ggml-org/Qwen3-Reranker-0.6B-Q8_0-GGUF/resolve/main/qwen3-reranker-0.6b-q8_0.gguf"

  "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.1/kokoro-v1.0.onnx"
  "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.1/voices-v1.0.bin"

  "https://huggingface.co/cstr/qwen3-asr-0.6b-GGUF/blob/main/qwen3-asr-0.6b-q4_k-imatrix.gguf"
)

BASE_DIR="/opt/models"
BROWSER_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
export HF_XET_HIGH_PERFORMANCE=1

# Ensure base model directory exists and is writable by current user
if [ ! -d "$BASE_DIR" ] || [ ! -w "$BASE_DIR" ]; then
  sudo mkdir -p "$BASE_DIR" && sudo chown -R "$USER:$USER" "$BASE_DIR"
fi

# Ensure huggingface-cli command is available
HF_CMD=""
ensure_hf_cli() {
  if [ -n "$HF_CMD" ]; then
    return 0
  fi
  if command -v huggingface-cli >/dev/null 2>&1; then
    HF_CMD="huggingface-cli"
  elif command -v hf >/dev/null 2>&1; then
    HF_CMD="hf"
  else
    echo "[INFO] Installing huggingface_hub[cli]..."
    pip install -U "huggingface_hub[cli]" --break-system-packages
    if command -v huggingface-cli >/dev/null 2>&1; then
      HF_CMD="huggingface-cli"
    else
      HF_CMD="hf"
    fi
  fi
}

urldecode() {
  local s="${1//+/ }"
  printf '%b' "${s//%/\\x}"
}

# Prompt for HF_TOKEN only when needed and not already set in environment.
# Returns 0 if token is available, 1 if user left it blank to skip.
ensure_hf_token() {
  if [ -n "${HF_TOKEN:-}" ]; then
    return 0
  fi
  echo ""
  echo "[INFO] This HuggingFace resource requires HF_TOKEN."
  local input_token=""
  read -r -p "HF_TOKEN (Blank to Skip): " input_token
  if [ -z "$input_token" ]; then
    return 1
  fi
  export HF_TOKEN="$input_token"
  return 0
}

# Prompt for CIVITAI_TOKEN only when needed and not already set in environment.
# Returns 0 if token is available, 1 if user left it blank to skip.
ensure_civitai_token() {
  if [ -n "${CIVITAI_TOKEN:-}" ]; then
    return 0
  fi
  echo ""
  echo "[INFO] This Civitai resource requires CIVITAI_TOKEN."
  local input_token=""
  read -r -p "CIVITAI_TOKEN (Blank to Skip): " input_token
  if [ -z "$input_token" ]; then
    return 1
  fi
  export CIVITAI_TOKEN="$input_token"
  return 0
}

# Append CIVITAI_TOKEN query param to a Civitai URL if not already present
append_civitai_token() {
  local u="$1"
  if [ -n "${CIVITAI_TOKEN:-}" ] && [[ "$u" != *"token="* ]]; then
    if [[ "$u" == *"?"* ]]; then
      u="${u}&token=${CIVITAI_TOKEN}"
    else
      u="${u}?token=${CIVITAI_TOKEN}"
    fi
  fi
  printf '%s' "$u"
}

# Lightweight probe to check if a URL requires authentication (401/403 or redirect to /login).
# Returns 0 if auth is required, 1 otherwise.
url_needs_auth_token() {
  local check_url="$1"
  command -v curl >/dev/null 2>&1 || return 1

  local probe
  probe="$(curl -sS -I -A "$BROWSER_UA" -o /dev/null -w '%{http_code}\t%{redirect_url}' "$check_url" 2>/dev/null || true)"
  local http_code redirect_url
  IFS=$'\t' read -r http_code redirect_url <<< "$probe"

  if [[ "$http_code" == "401" || "$http_code" == "403" ]]; then
    return 0
  fi
  if [[ "$redirect_url" =~ /login([/?#]|$) ]]; then
    return 0
  fi
  return 1
}

# Parse HuggingFace / GitHub / Civitai URL
# Target folder is <owner>__<repo> (or Civitai-<id>__<slug> for Civitai models)
parse_url_entry() {
  local entry="${1%/}"
  M_TYPE=""
  M_REPO=""
  M_DIR=""
  M_URL=""
  M_OUT=""
  M_CIVITAI_ID=""
  M_CIVITAI_VER=""
  M_CIVITAI_SLUG=""
  M_CIVITAI_FRAG=""

  if [[ "$entry" =~ ^https?://huggingface\.co/([^/]+/[^/]+)/(blob|resolve)/[^/]+/(.+)$ ]]; then
    M_TYPE="file"
    M_REPO="${BASH_REMATCH[1]}"
    M_DIR="${M_REPO/\//__}"
    M_URL="${entry/\/blob\//\/resolve\/}"
    M_OUT="$(urldecode "$(basename "${M_URL%%\?*}")")"
  elif [[ "$entry" =~ ^https?://huggingface\.co/([^/]+/[^/]+)(/tree/.*)?$ ]]; then
    M_TYPE="dir"
    M_REPO="${BASH_REMATCH[1]}"
    M_DIR="${M_REPO/\//__}"
    M_OUT="$M_DIR"
  elif [[ "$entry" =~ ^https?://github\.com/([^/]+/[^/]+)/releases/download/[^/]+/(.+)$ ]]; then
    M_TYPE="file"
    M_REPO="${BASH_REMATCH[1]}"
    M_DIR="${M_REPO/\//__}"
    M_URL="$entry"
    M_OUT="$(urldecode "$(basename "${M_URL%%\?*}")")"
  elif [[ "$entry" =~ ^https?://github\.com/([^/]+/[^/]+)/(blob|raw)/[^/]+/(.+)$ ]]; then
    M_TYPE="file"
    M_REPO="${BASH_REMATCH[1]}"
    M_DIR="${M_REPO/\//__}"
    M_URL="${entry/\/blob\//\/raw\/}"
    M_OUT="$(urldecode "$(basename "${M_URL%%\?*}")")"
  elif [[ "$entry" =~ ^https?://civitai\.com/models/([0-9]+)(/([^/?#]+))?(\?([^#]+))?(#(.+))?$ ]]; then
    M_TYPE="civitai_model"
    M_CIVITAI_ID="${BASH_REMATCH[1]}"
    M_CIVITAI_SLUG="${BASH_REMATCH[3]:-}"
    local query_str="${BASH_REMATCH[5]:-}"
    M_CIVITAI_FRAG="${BASH_REMATCH[7]:-}"
    if [[ "$query_str" =~ modelVersionId=([0-9]+) ]]; then
      M_CIVITAI_VER="${BASH_REMATCH[1]}"
    fi
    M_REPO="Civitai/model_${M_CIVITAI_ID}"
    if [ -n "$M_CIVITAI_SLUG" ]; then
      M_DIR="Civitai-${M_CIVITAI_ID}__${M_CIVITAI_SLUG}"
    else
      M_DIR="Civitai-${M_CIVITAI_ID}__<Model_Title>"
    fi
    M_URL="$entry"
    M_OUT="${M_CIVITAI_FRAG:-<Model_Filename>}"
  elif [[ "$entry" =~ ^https?://civitai\.com/api/download/models/([0-9]+)(#(.+))?$ ]]; then
    M_TYPE="file"
    local model_ver="${BASH_REMATCH[1]}"
    local frag_name="${BASH_REMATCH[3]:-civitai_model_${model_ver}.safetensors}"
    M_REPO="Civitai/model_${model_ver}"
    M_DIR="Civitai-${model_ver}__model"
    M_URL="https://civitai.com/api/download/models/${model_ver}"
    M_OUT="$(urldecode "$frag_name")"
  else
    echo "[ERROR] Unsupported URL format: $entry"
    return 1
  fi
  return 0
}

# Find an already-installed completed file for a Civitai model ID under $BASE_DIR/Civitai-<id>__*
find_installed_civitai_file() {
  local model_id="$1"
  local found=""
  shopt -s nullglob
  local d f
  for d in "$BASE_DIR"/Civitai-"${model_id}"__*; do
    [ -d "$d" ] || continue
    while IFS= read -r -d '' f; do
      if [ ! -f "${f}.aria2" ]; then
        found="$f"
        break
      fi
    done < <(find "$d" -type f ! -name "*.aria2" -print0 2>/dev/null | sort -z)
    [ -n "$found" ] && break
  done
  shopt -u nullglob
  printf '%s' "$found"
}

# Download a single file into <BASE_DIR>/<owner>__<repo>/
download_file_url() {
  local url="$1"
  local folder_name="$2"
  local out_name="$3"
  local target_dir="$BASE_DIR/$folder_name"

  mkdir -p "$target_dir"

  if [ -f "$target_dir/$out_name" ] && [ ! -f "$target_dir/$out_name.aria2" ]; then
    echo "[SKIP] $target_dir/$out_name already exists."
    return 0
  fi

  local is_hf=0
  local is_civitai=0
  local aria_headers=(--user-agent="$BROWSER_UA")
  local curl_headers=(-A "$BROWSER_UA")
  local aria_conns=16

  if [[ "$url" =~ ^https?://huggingface\.co/ ]]; then
    is_hf=1
    if [ -n "${HF_TOKEN:-}" ]; then
      aria_headers+=(--header="Authorization: Bearer $HF_TOKEN")
      curl_headers+=(-H "Authorization: Bearer $HF_TOKEN")
    elif url_needs_auth_token "$url"; then
      if ! ensure_hf_token; then
        echo "[SKIP] Skipping HuggingFace file '$out_name' (HF_TOKEN required)."
        return 0
      fi
      aria_headers+=(--header="Authorization: Bearer $HF_TOKEN")
      curl_headers+=(-H "Authorization: Bearer $HF_TOKEN")
    fi
  elif [[ "$url" =~ ^https?://civitai\.com/ ]]; then
    is_civitai=1
    aria_conns=4
    if [ -n "${CIVITAI_TOKEN:-}" ]; then
      url="$(append_civitai_token "$url")"
    elif url_needs_auth_token "$url"; then
      if ! ensure_civitai_token; then
        echo "[SKIP] Skipping Civitai file '$out_name' (CIVITAI_TOKEN required)."
        return 0
      fi
      url="$(append_civitai_token "$url")"
    fi
  fi

  local rc=0
  local attempt
  for attempt in 1 2; do
    rc=0
    if [ "$is_civitai" -eq 0 ] && command -v aria2c >/dev/null 2>&1; then
      echo "[ARIA2] Downloading $out_name -> $target_dir/..."
      aria2c -x "$aria_conns" -s "$aria_conns" -k 1M -c --file-allocation=none \
        "${aria_headers[@]}" \
        "$url" \
        -d "$target_dir" -o "$out_name" || rc=$?

      # Fallback to curl if aria2c fails (e.g., Civitai B2 CDN 403 on multi-connection)
      if [ "$rc" -ne 0 ] && command -v curl >/dev/null 2>&1; then
        echo "[WARN] aria2c failed (exit $rc) for $out_name. Falling back to curl..."
        rm -f "$target_dir/$out_name.aria2"
        rc=0
        curl -fL -C - "${curl_headers[@]}" -o "$target_dir/$out_name" "$url" || rc=$?
      fi
    elif command -v curl >/dev/null 2>&1; then
      echo "[CURL] Downloading $out_name -> $target_dir/..."
      curl -fL -C - "${curl_headers[@]}" -o "$target_dir/$out_name" "$url" || rc=$?
    else
      echo "[ERROR] Neither aria2c nor curl found on system."
      return 1
    fi

    if [ "$rc" -eq 0 ]; then
      break
    fi

    # If a HuggingFace download failed without a token on attempt 1, prompt for HF_TOKEN and retry once
    if [ "$is_hf" -eq 1 ] && [ -z "${HF_TOKEN:-}" ] && [ "$attempt" -eq 1 ]; then
      rm -f "$target_dir/$out_name.aria2"
      echo "[INFO] Download failed without HF_TOKEN; authentication may be required."
      if ! ensure_hf_token; then
        echo "[SKIP] Skipping HuggingFace file '$out_name' (no HF_TOKEN provided)."
        return 0
      fi
      aria_headers+=(--header="Authorization: Bearer $HF_TOKEN")
      curl_headers+=(-H "Authorization: Bearer $HF_TOKEN")
      continue
    fi

    # If a Civitai download failed without a token on attempt 1, prompt for CIVITAI_TOKEN and retry once
    if [ "$is_civitai" -eq 1 ] && [ -z "${CIVITAI_TOKEN:-}" ] && [ "$attempt" -eq 1 ]; then
      rm -f "$target_dir/$out_name.aria2"
      echo "[INFO] Download failed without CIVITAI_TOKEN; authentication may be required."
      if ! ensure_civitai_token; then
        echo "[SKIP] Skipping Civitai file '$out_name' (no CIVITAI_TOKEN provided)."
        return 0
      fi
      url="$(append_civitai_token "$url")"
      continue
    fi
    break
  done

  if [ "$rc" -ne 0 ]; then
    echo "[WARN] Download failed (exit $rc) for $out_name. Continuing..."
    rm -f "$target_dir/$out_name.aria2"
    return 0
  fi
}

# Resolve a Civitai model page URL (https://civitai.com/models/<id>) via API and download
download_civitai_model() {
  local model_id="$1"
  local ver_id="$2"
  local url_slug="$3"
  local frag_override="$4"

  if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    echo "[ERROR] Both curl and python3 are required to resolve Civitai model URLs."
    return 1
  fi

  echo "[CIVITAI] Resolving metadata for model ID: $model_id..."

  # Try to detect canonical slug from redirect if not provided in URL
  local detected_slug="$url_slug"
  if [ -z "$detected_slug" ]; then
    local eff_url
    eff_url="$(curl -sIL -A "$BROWSER_UA" -o /dev/null -w '%{url_effective}' "https://civitai.com/models/${model_id}" 2>/dev/null || true)"
    if [[ "$eff_url" =~ /models/${model_id}/([^/?#]+) ]]; then
      detected_slug="${BASH_REMATCH[1]}"
    fi
  fi

  local api_url="https://civitai.com/api/v1/models/${model_id}"
  local api_headers=(-A "$BROWSER_UA")
  if [ -n "${CIVITAI_TOKEN:-}" ]; then
    api_headers+=(-H "Authorization: Bearer ${CIVITAI_TOKEN}")
  fi

  local api_resp api_status api_json
  api_resp="$(curl -sSL "${api_headers[@]}" -w $'\n%{http_code}' "$api_url" 2>/dev/null || true)"
  api_status="${api_resp##*$'\n'}"
  api_json="${api_resp%$'\n'*}"

  # Prompt for CIVITAI_TOKEN only if the API returned 401/403 and no token was set
  if [[ "$api_status" == "401" || "$api_status" == "403" ]] && [ -z "${CIVITAI_TOKEN:-}" ]; then
    if ! ensure_civitai_token; then
      echo "[SKIP] Skipping Civitai model $model_id (CIVITAI_TOKEN required)."
      return 0
    fi
    api_resp="$(curl -sSL -A "$BROWSER_UA" -H "Authorization: Bearer ${CIVITAI_TOKEN}" -w $'\n%{http_code}' "$api_url" 2>/dev/null || true)"
    api_status="${api_resp##*$'\n'}"
    api_json="${api_resp%$'\n'*}"
  fi

  if [[ "$api_status" != "200" ]] || [ -z "$api_json" ]; then
    echo "[WARN] Failed to fetch Civitai API metadata for model $model_id (HTTP ${api_status:-ERR}). Skipping..."
    return 0
  fi

  local parsed
  parsed="$(
    CIVITAI_JSON="$api_json" \
    CIVITAI_VER="$ver_id" \
    CIVITAI_SLUG="$detected_slug" \
    CIVITAI_FRAG="$frag_override" \
    python3 - <<'PY'
import json, os, re, sys

try:
    data = json.loads(os.environ["CIVITAI_JSON"])
except Exception:
    sys.exit(1)

versions = data.get("modelVersions") or []
if not versions:
    sys.exit(1)

target_ver = os.environ.get("CIVITAI_VER", "").strip()
ver = None
if target_ver:
    for v in versions:
        if str(v.get("id")) == target_ver:
            ver = v
            break
if ver is None:
    ver = versions[0]

files = ver.get("files") or []
primary_file = next((f for f in files if f.get("primary")), files[0] if files else {})

dl_url = primary_file.get("downloadUrl") or ver.get("downloadUrl") or f"https://civitai.com/api/download/models/{ver['id']}"
frag = os.environ.get("CIVITAI_FRAG", "").strip()
filename = frag or primary_file.get("name") or f"civitai_model_{ver['id']}.safetensors"

slug = os.environ.get("CIVITAI_SLUG", "").strip()
if not slug:
    name = data.get("name") or f"model-{data.get('id', 'unknown')}"
    s = name.replace("|", " or ").replace("&", " and ")
    s = s.replace(".", "")
    s = re.sub(r"[^a-zA-Z0-9]+", "-", s).strip("-").lower()
    slug = s or f"model-{data.get('id', 'unknown')}"

print(f"{slug}\t{dl_url}\t{filename}")
PY
  )" || {
    echo "[WARN] Failed to parse Civitai API response for model $model_id. Skipping..."
    return 0
  }

  local resolved_slug resolved_url resolved_name
  IFS=$'\t' read -r resolved_slug resolved_url resolved_name <<< "$parsed"

  local folder_name="Civitai-${model_id}__${resolved_slug}"
  echo "[CIVITAI] Target: ${BASE_DIR}/${folder_name}/${resolved_name}"
  download_file_url "$resolved_url" "$folder_name" "$resolved_name"
}

# Download a full HuggingFace repository into <BASE_DIR>/<owner>__<repo>/
download_repo_dir() {
  local repo="$1"
  local folder_name="$2"
  local target_dir="$BASE_DIR/$folder_name"

  ensure_hf_cli
  mkdir -p "$target_dir"

  # Probe repo API if HF_TOKEN is not set, prompt only if 401/403
  if [ -z "${HF_TOKEN:-}" ] && url_needs_auth_token "https://huggingface.co/api/models/${repo}"; then
    if ! ensure_hf_token; then
      echo "[SKIP] Skipping HuggingFace repo '$repo' (HF_TOKEN required)."
      return 0
    fi
  fi

  local rc=0
  local attempt
  for attempt in 1 2; do
    local cli_args=()
    if [ -n "${HF_TOKEN:-}" ]; then
      cli_args=(--token "$HF_TOKEN")
    fi

    echo "[HF-CLI] Downloading full repository \"$repo\" -> \"$target_dir\"..."
    rc=0
    "$HF_CMD" download "$repo" --local-dir "$target_dir" "${cli_args[@]}" || rc=$?

    if [ "$rc" -eq 0 ]; then
      break
    fi

    if [ -z "${HF_TOKEN:-}" ] && [ "$attempt" -eq 1 ]; then
      echo "[INFO] Repository download failed without HF_TOKEN; authentication may be required."
      if ! ensure_hf_token; then
        echo "[SKIP] Skipping HuggingFace repo '$repo' (no HF_TOKEN provided)."
        return 0
      fi
      continue
    fi
    break
  done

  if [ "$rc" -ne 0 ]; then
    echo "[WARN] Failed to download repository \"$repo\" (exit $rc). Continuing..."
  fi
}

# Install all models defined in MODELS array
install_all_models() {
  echo ""
  echo "=== Installing All Configured Models ==="
  for entry in "${MODELS[@]}"; do
    parse_url_entry "$entry" || continue
    if [[ "$M_TYPE" == "file" ]]; then
      download_file_url "$M_URL" "$M_DIR" "$M_OUT"
    elif [[ "$M_TYPE" == "civitai_model" ]]; then
      download_civitai_model "$M_CIVITAI_ID" "$M_CIVITAI_VER" "$M_CIVITAI_SLUG" "$M_CIVITAI_FRAG"
    else
      download_repo_dir "$M_REPO" "$M_DIR"
    fi
  done
}

print_header_and_usage() {
  echo ""
  echo "================================================================================"
  echo " [94] Model Download & Cleanup Manager"
  echo "================================================================================"
  echo " Parameters:"
  echo "   Model Directory : $BASE_DIR"
  echo "   HF_TOKEN        : ${HF_TOKEN:-Empty}"
  echo "   CIVITAI_TOKEN   : ${CIVITAI_TOKEN:-Empty}"
  echo ""
  echo " Quick Usage (HuggingFace / Civitai Models):"
  echo "   pip install \"huggingface_hub[cli]\" --break-system-packages"
  echo "   export HF_TOKEN=\"${HF_TOKEN:-<Your_Hugging_Face_Token>}\""
  echo "   HF_XET_HIGH_PERFORMANCE=1 huggingface-cli download \"OS-Software/Swift-Qwen4-35B-A3B-Uncensored-Heretic-GGUF\" Swift-Qwen4-35B-A3B-Uncensored-Heretic-UD-Q4_K_XL-00001-of-00002.gguf --token \"${HF_TOKEN:-<Your_Hugging_Face_Token>}\" --local-dir $BASE_DIR"
  echo "   export CIVITAI_TOKEN=\"${CIVITAI_TOKEN:-<Your_Civitai_API_Key>}\""
  echo "   curl -fL -C - -O -J -A \"Mozilla/5.0\" \"https://civitai.com/api/download/models/<Model_ID>?token=${CIVITAI_TOKEN:-<Your_Civitai_API_Key>}\""
  echo "================================================================================"
}

# Scan __ directories and their files into numbered menu entries starting at index 2
scan_double_underscore_items() {
  ITEM_PATHS=()
  ITEM_LABELS=()

  shopt -s nullglob
  for d in "$BASE_DIR"/*__*; do
    [ -d "$d" ] || continue
    d="${d%/}"
    local dir_name
    dir_name="$(basename "$d")"

    # Add the __ directory itself
    ITEM_PATHS+=("$d")
    ITEM_LABELS+=("${dir_name}/")

    # Add files inside this __ directory (excluding temporary .aria2 files)
    while IFS= read -r -d '' file_path; do
      local rel_name
      rel_name="${file_path#"$d"/}"
      ITEM_PATHS+=("$file_path")
      ITEM_LABELS+=("└─ ${rel_name}")
    done < <(find "$d" -type f ! -name "*.aria2" -print0 | sort -z)
  done
  shopt -u nullglob
}

# Print numbered menu: 1 = Install, 2+ = __ directories and files to delete
print_menu() {
  echo "[1] Install (Download all listed models)"
  # List configured download items under option [1] with source URL and install status
  local m_idx=1
  for entry in "${MODELS[@]}"; do
    parse_url_entry "$entry" >/dev/null 2>&1 || continue
    printf " └─%2d) %s\n" "$m_idx" "$entry"
    if [[ "$M_TYPE" == "file" ]]; then
      local target_path="${BASE_DIR}/${M_DIR}/${M_OUT}"
      if [ -f "$target_path" ] && [ ! -f "${target_path}.aria2" ]; then
        echo "     - Installed at: \"${target_path}\""
      else
        echo "     * Will download to: \"${target_path}\""
      fi
    elif [[ "$M_TYPE" == "civitai_model" ]]; then
      local installed_file
      installed_file="$(find_installed_civitai_file "$M_CIVITAI_ID")"
      if [ -n "$installed_file" ]; then
        echo "     - Installed at: \"${installed_file}\""
      else
        echo "     * Will download to: \"${BASE_DIR}/${M_DIR}/${M_OUT}\""
      fi
    else
      local target_dir="${BASE_DIR}/${M_DIR}"
      if [ -d "$target_dir" ] && [ -n "$(find "$target_dir" -maxdepth 1 -mindepth 1 ! -name "*.aria2" -print -quit 2>/dev/null)" ]; then
        echo "     - Installed at: \"${target_dir}/\""
      else
        echo "     * Will download to: \"${target_dir}/\""
      fi
    fi
    ((m_idx++))
  done

  echo "--------------------------------------------------------------------------------"
  echo "Downloaded listed models, input number to delete:"
  if [ "${#ITEM_PATHS[@]}" -eq 0 ]; then
    echo "    (No downloaded file found under $BASE_DIR)"
  else
    local idx
    for i in "${!ITEM_PATHS[@]}"; do
      idx=$((i + 2))
      local item_path="${ITEM_PATHS[$i]}"
      local item_label="${ITEM_LABELS[$i]}"
      local item_size
      item_size=$(du -sh "$item_path" 2>/dev/null | cut -f1)
      printf "%4s %s (%s)\n" "[$idx]" "$item_label" "$item_size"
    done
  fi
}

# Delete selected directory or file after confirmation
delete_selected_item() {
  local arr_idx="$1"
  local target="${ITEM_PATHS[$arr_idx]}"
  local label="${ITEM_LABELS[$arr_idx]}"

  if [[ -z "$target" || "$target" != "$BASE_DIR/"* ]]; then
    echo "[ERROR] Refusing to delete path outside $BASE_DIR: $target"
    return 1
  fi

  local ttype="DIR"
  if [ -f "$target" ]; then
    ttype="FILE"
  fi

  read -r -p "Delete [$ttype] \"$label\"? [y/N]: " confirm
  if [[ "${confirm,,}" == "y" ]]; then
    if [[ "$ttype" == "FILE" ]]; then
      rm -f "$target" "${target}.aria2"
    else
      rm -rf "$target"
    fi
    echo "[OK] Deleted \"$label\"."
  else
    echo "[CANCELLED]"
  fi
}

# Main interactive loop
while true; do
  print_header_and_usage
  scan_double_underscore_items
  print_menu

  echo ""
  read -r -p "Select option (Blank to Quit): " choice

  # Blank input terminates the script
  if [[ -z "$choice" ]]; then
    break
  elif [[ "$choice" == "1" ]]; then
    install_all_models
  elif [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 2 ]; then
    arr_idx=$((choice - 2))
    if [ "$arr_idx" -lt "${#ITEM_PATHS[@]}" ]; then
      delete_selected_item "$arr_idx"
    else
      echo "[ERROR] Invalid selection: $choice"
    fi
  else
    echo "[ERROR] Invalid input. Enter 1 to install, other numbers to delete, or Blank to Quit."
  fi
done