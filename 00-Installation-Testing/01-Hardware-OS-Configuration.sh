#!/usr/bin/env bash
# ================================================================================
#  [1] Hardware & OS Configuration
#  WSL2 Ubuntu 24.04, /etc/wsl.conf, Base Utilities
#
#  Usage: ./01-Hardware-OS-Configuration.sh [-test|-delete]
#         (No arguments: Install if new, or Re-apply & Restart if already installed)
# ================================================================================
set -e

fail_exit() { echo -e "$1"; exit 1; }

# Ensure /etc/wsl.conf has a [boot] section containing required settings.
# Existing sections (e.g. [user]) and other keys are preserved untouched.
ensure_wsl_conf() {
  local conf="/etc/wsl.conf"
  local has_boot=0 has_systemd=0 has_cmd=0

  if [ -f "$conf" ]; then
    eval "$(awk '
      /^[[:space:]]*\[boot\][[:space:]]*$/ { in_boot=1; has_boot=1; next }
      /^[[:space:]]*\[.*\][[:space:]]*$/    { in_boot=0; next }
      in_boot && /^[[:space:]]*systemd[[:space:]]*=[[:space:]]*true([[:space:]]|$)/ { has_systemd=1 }
      in_boot && /^[[:space:]]*command[[:space:]]*=.*mount --make-rshared \//        { has_cmd=1 }
      END { printf "has_boot=%d has_systemd=%d has_cmd=%d\n", has_boot+0, has_systemd+0, has_cmd+0 }
    ' "$conf")"
  fi

  if [ "$has_boot" -eq 0 ]; then
    # Append [boot] section with both required lines (or create file if missing)
    {
      [ -s "$conf" ] && echo ""
      echo "[boot]"
      echo "systemd=true"
      echo 'command = "mount --make-rshared /"'
    } | sudo tee -a "$conf" >/dev/null
  elif [ "$has_systemd" -eq 0 ] || [ "$has_cmd" -eq 0 ]; then
    # Insert missing line(s) at the bottom of the existing [boot] section
    local tmp
    tmp=$(mktemp)
    awk -v add_sys="$((1 - has_systemd))" -v add_cmd="$((1 - has_cmd))" '
      function flush_missing() {
        if (add_sys) print "systemd=true"
        if (add_cmd) print "command = \"mount --make-rshared /\""
        flushed = 1
      }
      function flush_blanks() {
        for (i = 1; i <= blank_count; i++) print ""
        blank_count = 0
      }
      /^[[:space:]]*\[boot\][[:space:]]*$/ {
        in_boot = 1
        print
        next
      }
      /^[[:space:]]*\[.*\][[:space:]]*$/ {
        if (in_boot && !flushed) {
          flush_missing()
          flush_blanks()
        }
        in_boot = 0
        print
        next
      }
      {
        if (in_boot) {
          if (/^[[:space:]]*$/) {
            blank_count++
          } else {
            flush_blanks()
            print
          }
        } else {
          print
        }
      }
      END {
        if (in_boot && !flushed) {
          flush_missing()
        }
        flush_blanks()
      }
    ' "$conf" > "$tmp"
    sudo cp "$tmp" "$conf"
    rm -f "$tmp"
  fi

  sudo chmod 644 "$conf"
}

do_install() {
  local already_installed=0

  if [ -f "/etc/wsl.conf" ] && [ -f "/etc/sysctl.d/99-inotify.conf" ] && \
     command -v curl >/dev/null 2>&1 && command -v wget >/dev/null 2>&1 && \
     command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 && \
     command -v ssh >/dev/null 2>&1; then
    already_installed=1
  fi

  echo "=== Configuring /etc/wsl.conf ==="
  ensure_wsl_conf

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
  if [ -f "/etc/wsl.conf" ]; then
    echo "[OK] /etc/wsl.conf exists"
    local has_systemd=0 has_cmd=0
    eval "$(awk '
      /^[[:space:]]*\[boot\][[:space:]]*$/ { in_boot=1; next }
      /^[[:space:]]*\[.*\][[:space:]]*$/    { in_boot=0; next }
      in_boot && /^[[:space:]]*systemd[[:space:]]*=[[:space:]]*true([[:space:]]|$)/ { has_systemd=1 }
      in_boot && /^[[:space:]]*command[[:space:]]*=.*mount --make-rshared \//        { has_cmd=1 }
      END { printf "has_systemd=%d has_cmd=%d\n", has_systemd+0, has_cmd+0 }
    ' /etc/wsl.conf)"

    if [ "$has_systemd" -eq 1 ]; then
      echo "[OK] /etc/wsl.conf [boot] contains systemd=true"
    else
      fail_exit "[FAIL] /etc/wsl.conf [boot] missing systemd=true"
    fi

    if [ "$has_cmd" -eq 1 ]; then
      echo "[OK] /etc/wsl.conf [boot] contains rshared mount command"
    else
      fail_exit "[FAIL] /etc/wsl.conf [boot] missing rshared mount command"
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