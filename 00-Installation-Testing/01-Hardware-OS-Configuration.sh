#!/usr/bin/env bash
# ================================================================================
#  [1] Hardware & OS Configuration
#  WSL2 Ubuntu 24.04, /etc/wsl.conf, Windows .wslconfig, Base Utilities
#
#  Usage: ./01-Hardware-OS-Configuration.sh [-test|-delete]
#         (No arguments: Install if new, or Re-apply & Restart if already installed)
# ================================================================================
set -e

fail_exit() { echo -e "$1"; exit 1; }

find_wslconfig() {
  if [ -f "./.wslconfig" ]; then
    echo "./.wslconfig"
    return 0
  fi
  if [ -f "$HOME/.wslconfig" ]; then
    echo "$HOME/.wslconfig"
    return 0
  fi
  if command -v cmd.exe >/dev/null 2>&1 && command -v wslpath >/dev/null 2>&1; then
    local win_home
    win_home=$(cmd.exe /c "echo %USERPROFILE%" 2>/dev/null | tr -d '\r\n')
    if [ -n "$win_home" ]; then
      local wsl_cfg
      wsl_cfg="$(wslpath "$win_home")/.wslconfig"
      if [ -f "$wsl_cfg" ]; then
        echo "$wsl_cfg"
        return 0
      fi
    fi
  fi
  return 1
}

check_wslconfig() {
  local mode="${1:-quiet}"
  local cfg
  if ! cfg=$(find_wslconfig); then
    [ "$mode" = "verbose" ] && echo "[FAIL] .wslconfig not found (checked ./.wslconfig, ~/.wslconfig, and Windows %USERPROFILE%\\.wslconfig)"
    return 1
  fi

  [ "$mode" = "verbose" ] && echo "[OK] .wslconfig found at: $cfg"

  # Critical .wslconfig keys required by [2]-[21]:
  # - swap=0                     : Required by K3s/Kubernetes & prevents LLM/ROCm swap thrashing
  # - autoMemoryReclaim=disabled : Required by ROCm/llama.cpp/CrispASR to prevent VRAM/RAM reclamation
  # - networkingMode=mirrored    : Required by Ingress-Nginx hostNetwork, Tailscale & local sslip.io routing
  # - dnsTunneling=true          : Required for reliable DNS resolution in mirrored mode (ESO, CF Tunnel, SearXNG)
  local required_keys=(
    "swap=0"
    "autoMemoryReclaim=disabled"
    "networkingMode=mirrored"
    "dnsTunneling=true"
  )

  local missing=0
  local clean_cfg
  clean_cfg=$(tr -d '\r' < "$cfg")

  for kv in "${required_keys[@]}"; do
    local key="${kv%%=*}"
    local val="${kv#*=}"
    if echo "$clean_cfg" | grep -qiE "^[[:space:]]*${key}[[:space:]]*=[[:space:]]*${val}[[:space:]]*$"; then
      [ "$mode" = "verbose" ] && echo "[OK] .wslconfig contains ${kv}"
    else
      [ "$mode" = "verbose" ] && echo "[FAIL] .wslconfig missing critical setting: ${kv}"
      missing=1
    fi
  done

  return "$missing"
}

do_install() {
  local DIR="$HOME/01-Hardware-OS-Configuration"
  local already_installed=0

  if [ -f "/etc/wsl.conf" ] && [ -f "/etc/sysctl.d/99-inotify.conf" ] && \
     command -v curl >/dev/null 2>&1 && command -v wget >/dev/null 2>&1 && \
     command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 && \
     command -v ssh >/dev/null 2>&1 && check_wslconfig quiet; then
    already_installed=1
  fi

  if ! check_wslconfig quiet; then
    echo "[WARN] .wslconfig is missing or incomplete. Required settings for [2]-[21]:"
    echo "       swap=0, autoMemoryReclaim=disabled, networkingMode=mirrored, dnsTunneling=true"
  fi

  echo "=== Applying /etc/wsl.conf ==="
  sudo cp "$DIR/wsl.conf" /etc/wsl.conf
  sudo chmod 644 /etc/wsl.conf

  if [ "$already_installed" -eq 0 ]; then
    echo "=== Installing base utilities ==="
    sudo apt-get update -y
    sudo apt-get install -y curl wget jq git ca-certificates gnupg openssh-server
  fi

  echo "=== Configuring system sysctl limits (inotify limits for eBPF / K8s) ==="
  sudo sysctl -w fs.inotify.max_user_instances=8192 >/dev/null 2>&1
  sudo sysctl -w fs.inotify.max_user_watches=1048576 >/dev/null 2>&1
  echo "fs.inotify.max_user_instances=8192" | sudo tee /etc/sysctl.d/99-inotify.conf >/dev/null
  echo "fs.inotify.max_user_watches=1048576" | sudo tee -a /etc/sysctl.d/99-inotify.conf >/dev/null

  if [ "$already_installed" -eq 1 ]; then
    echo "=== Reloading sysctl & restarting SSH service ==="
    sudo sysctl --system >/dev/null 2>&1 || true
    sudo systemctl restart ssh 2>/dev/null || sudo service ssh restart 2>/dev/null || fail_exit "[FAIL] Failed to restart ssh service."
    echo "=== [1 Re-apply & Restart Completed Successfully] ==="
  else
    echo "=== [1 Installation Finished Successfully] ==="
  fi
}

do_test() {
  if ! check_wslconfig verbose; then
    fail_exit "[FAIL] .wslconfig critical settings check failed"
  fi

  if [ -f "/etc/wsl.conf" ]; then
    echo "[OK] /etc/wsl.conf exists"
    if grep -q "mount --make-rshared" /etc/wsl.conf; then
      echo "[OK] /etc/wsl.conf contains rshared mount command"
    else
      fail_exit "[FAIL] /etc/wsl.conf missing rshared mount command"
    fi
  else
    fail_exit "[FAIL] /etc/wsl.conf not found"
  fi

  for cmd in curl wget jq git ssh; do
    if command -v "$cmd" >/dev/null 2>&1; then
      echo "[OK] Command $cmd is available"
    else
      fail_exit "[FAIL] Command $cmd not found"
    fi
  done
  echo "=== [1 Verification Completed Successfully] ==="
}

do_delete() {
  echo "=== Cleaning up custom sysctl limits ==="
  sudo rm -f /etc/sysctl.d/99-inotify.conf
  sudo sysctl --system >/dev/null 2>&1 || true
  echo "=== [1 Deletion Completed Successfully] ==="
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
