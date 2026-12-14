#!/usr/bin/env bash
set -uo pipefail
# ================================================================================
#  [94] Download GGUF & Full-Directory HuggingFace Models
#  Supports Direct HuggingFace File URLs and Full Repository Directory URLs
# ================================================================================
# [Edit Model Download List In Below MODEL]
# Supported formats (all saved into /opt/models/<owner>__<repo>/):
#   1. Direct HuggingFace File URL (blob/main or resolve/main):
#      "https://huggingface.co/<owner>/<repo>/blob/main/<file>.gguf"
#   2. Full HuggingFace Repository Directory URL:
#      "https://huggingface.co/<owner>/<repo>"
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
  if ! command -v huggingface-cli >/dev/null 2>&1; then
    echo "[INFO] Installing huggingface_hub[cli]..."
    pip install -U "huggingface_hub[cli]" --break-system-packages
  fi
  HF_CMD="huggingface-cli"
}

# Parse HuggingFace URL into Direct File (file) or Full Repo Directory (dir)
# Target folder is always <owner>__<repo>
parse_url_entry() {
  local entry="${1%/}"
  M_TYPE=""
  M_REPO=""
  M_DIR=""
  M_URL=""
  M_OUT=""

  if [[ "$entry" =~ ^https?://huggingface\.co/([^/]+/[^/]+)/(blob|resolve)/[^/]+/(.+)$ ]]; then
    M_TYPE="file"
    M_REPO="${BASH_REMATCH[1]}"
    M_DIR="${M_REPO/\//__}"
    M_URL="${entry/\/blob\//\/resolve\/}"
    M_OUT="$(basename "$M_URL")"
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
    M_OUT="$(basename "$M_URL")"
  elif [[ "$entry" =~ ^https?://github\.com/([^/]+/[^/]+)/(blob|raw)/[^/]+/(.+)$ ]]; then
    M_TYPE="file"
    M_REPO="${BASH_REMATCH[1]}"
    M_DIR="${M_REPO/\//__}"
    M_URL="${entry/\/blob\//\/raw\/}"
    M_OUT="$(basename "$M_URL")"
  else
    echo "[ERROR] Unsupported URL format: $entry"
    return 1
  fi
  return 0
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

  local aria_headers=()
  local curl_headers=()
  if [ -n "${HF_TOKEN:-}" ] && [[ "$url" =~ ^https?://huggingface\.co/ ]]; then
    aria_headers=(--header="Authorization: Bearer $HF_TOKEN")
    curl_headers=(-H "Authorization: Bearer $HF_TOKEN")
  fi

  if command -v aria2c >/dev/null 2>&1; then
    echo "[ARIA2] Downloading $out_name -> $target_dir/..."
    aria2c -x 16 -s 16 -k 1M -c --file-allocation=none \
      "${aria_headers[@]}" \
      "$url" \
      -d "$target_dir" -o "$out_name"
  elif command -v curl >/dev/null 2>&1; then
    echo "[CURL] Downloading $out_name -> $target_dir/..."
    curl -L -C - "${curl_headers[@]}" -o "$target_dir/$out_name" "$url"
  else
    echo "[ERROR] Neither aria2c nor curl found on system."
    return 1
  fi
}

# Download a full HuggingFace repository into <BASE_DIR>/<owner>__<repo>/
download_repo_dir() {
  local repo="$1"
  local folder_name="$2"
  local target_dir="$BASE_DIR/$folder_name"

  ensure_hf_cli
  mkdir -p "$target_dir"

  local cli_args=()
  if [ -n "${HF_TOKEN:-}" ]; then
    cli_args=(--token "$HF_TOKEN")
  fi

  echo "[HF-CLI] Downloading full repository \"$repo\" -> \"$target_dir\"..."
  "$HF_CMD" download "$repo" --local-dir "$target_dir" "${cli_args[@]}"
}

# Install all models defined in MODELS array
install_all_models() {
  echo ""
  echo "=== Installing All Configured Models ==="
  for entry in "${MODELS[@]}"; do
    parse_url_entry "$entry" || continue
    if [[ "$M_TYPE" == "file" ]]; then
      download_file_url "$M_URL" "$M_DIR" "$M_OUT"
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
  echo ""
  echo " Quick Usage:"
  echo "   pip install \"huggingface_hub[cli]\" --break-system-packages"
  echo "   export HF_TOKEN=\"${HF_TOKEN:-<Your_Hugging_Face_Token>}\""
  echo "   HF_XET_HIGH_PERFORMANCE=1 huggingface-cli download \"llmfan46/Qwen3.6-35B-A3B-uncensored-heretic-Native-MTP-Preserved-GGUF\" Qwen3.6-35B-A3B-uncensored-heretic-Native-MTP-Preserved-Q4_K_M.gguf --token \"${HF_TOKEN:-<Your_Hugging_Face_Token>}\" --local-dir $BASE_DIR"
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
      ITEM_LABELS+=("  └─ ${rel_name}")
    done < <(find "$d" -type f ! -name "*.aria2" -print0 | sort -z)
  done
  shopt -u nullglob
}

# Print numbered menu: 1 = Install, 2+ = __ directories and files to delete
print_menu() {
  echo "[1] Install (Download all listed models)"
  # List configured download items under option [1] with numbers
  local m_idx=1
  for entry in "${MODELS[@]}"; do
    parse_url_entry "$entry" >/dev/null 2>&1 || continue
    if [[ "$M_TYPE" == "file" ]]; then
      echo "  ${m_idx}. ${M_DIR}/${M_OUT}"
    else
      echo "  ${m_idx}. ${M_DIR}/ (Full Repo)"
    fi
    ((m_idx++))
  done

  echo ""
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
      printf "[%d] %s (%s)\n" "$idx" "$item_label" "$item_size"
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