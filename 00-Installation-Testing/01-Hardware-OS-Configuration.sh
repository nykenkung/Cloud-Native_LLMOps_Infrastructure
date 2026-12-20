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

# Determine the target Linux user (avoiding root if invoked via sudo)
get_default_user() {
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    echo "${SUDO_USER}"
  elif [ -n "${USER:-}" ] && [ "${USER}" != "root" ]; then
    echo "${USER}"
  else
    id -un
  fi
}

# Ensure /etc/wsl.conf has:
#   [boot]
#   systemd=true
#   command = "mount --make-rshared /"
#
#   [user]
#   default=<current_linux_user>
# Missing keys are inserted; existing keys with different values are updated in-place.
# All other sections and keys are preserved untouched.
ensure_wsl_conf() {
  local conf="/etc/wsl.conf"
  local target_user
  target_user="$(get_default_user)"

  local tmp
  tmp="$(mktemp)"

  python3 - "$conf" "$target_user" "$tmp" <<'PYEOF'
import os
import re
import sys

conf_path, target_user, out_path = sys.argv[1], sys.argv[2], sys.argv[3]

lines = []
if os.path.isfile(conf_path):
    with open(conf_path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()

# Parse into ordered list of (section_name_or_None, list_of_lines)
sections = []
cur_sec = None
cur_lines = []
sec_re = re.compile(r"^\s*\[([^\]]+)\]\s*$")

for ln in lines:
    m = sec_re.match(ln)
    if m:
        sections.append((cur_sec, cur_lines))
        cur_sec = m.group(1).strip()
        cur_lines = [ln]
    else:
        cur_lines.append(ln)
sections.append((cur_sec, cur_lines))

def ensure_section_keys(sections_list, sec_name, desired_kv):
    """Ensure desired_kv [(key, desired_line), ...] exist with exact values in [sec_name]."""
    target_idx = None
    for idx, (sname, _) in enumerate(sections_list):
        if sname is not None and sname.lower() == sec_name.lower():
            target_idx = idx
            break

    if target_idx is None:
        # Append new section cleanly
        if sections_list and sections_list[-1][1] and sections_list[-1][1][-1].strip() != "":
            sections_list[-1][1].append("")
        new_lines = [f"[{sec_name}]"] + [line_val for _, line_val in desired_kv]
        sections_list.append((sec_name, new_lines))
        return

    sec_lines = sections_list[target_idx][1]
    found_keys = set()

    for i in range(1, len(sec_lines)):
        raw = sec_lines[i]
        stripped = raw.strip()
        if not stripped or stripped.startswith(("#", ";")):
            continue
        for key, desired_line in desired_kv:
            if re.match(rf"^\s*{re.escape(key)}\s*=", raw):
                sec_lines[i] = desired_line
                found_keys.add(key)
                break

    # Insert any missing keys before trailing blank lines of the section
    missing = [desired_line for key, desired_line in desired_kv if key not in found_keys]
    if missing:
        insert_at = len(sec_lines)
        while insert_at > 1 and sec_lines[insert_at - 1].strip() == "":
            insert_at -= 1
        sec_lines[insert_at:insert_at] = missing

ensure_section_keys(sections, "boot", [
    ("systemd", "systemd=true"),
    ("command", 'command = "mount --make-rshared /"'),
])
ensure_section_keys(sections, "user", [
    ("default", f"default={target_user}"),
])

out_lines = []
for _, slines in sections:
    out_lines.extend(slines)

# Strip leading blank lines if file was previously empty
while out_lines and out_lines[0].strip() == "":
    out_lines.pop(0)

with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(out_lines) + "\n")
PYEOF

  sudo cp "$tmp" "$conf"
  rm -f "$tmp"
  sudo chmod 644 "$conf"
  echo "[OK] /etc/wsl.conf configured (systemd=true, command=\"mount --make-rshared /\", default=${target_user})"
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
    echo "=== [1] Re-apply & Restart Completed Successfully ==="
  else
    echo "=== [1] Installation Finished Successfully ==="
  fi
}

do_test() {
  local target_user
  target_user="$(get_default_user)"

  if [ -f "/etc/wsl.conf" ]; then
    echo "[OK] /etc/wsl.conf exists"
    local has_systemd=0 has_cmd=0 has_user=0
    eval "$(awk -v u="$target_user" '
      /^[[:space:]]*\[boot\][[:space:]]*$/ { sec="boot"; next }
      /^[[:space:]]*\[user\][[:space:]]*$/ { sec="user"; next }
      /^[[:space:]]*\[.*\][[:space:]]*$/   { sec="other"; next }
      sec=="boot" && /^[[:space:]]*systemd[[:space:]]*=[[:space:]]*true([[:space:]]|$)/ { has_systemd=1 }
      sec=="boot" && /^[[:space:]]*command[[:space:]]*=[[:space:]]*"mount --make-rshared \/"[[:space:]]*$/ { has_cmd=1 }
      sec=="user" && $0 ~ "^[[:space:]]*default[[:space:]]*=[[:space:]]*" u "([[:space:]]|$)" { has_user=1 }
      END { printf "has_systemd=%d has_cmd=%d has_user=%d\n", has_systemd+0, has_cmd+0, has_user+0 }
    ' /etc/wsl.conf)"

    if [ "$has_systemd" -eq 1 ]; then
      echo "[OK] /etc/wsl.conf [boot] contains systemd=true"
    else
      fail_exit "[FAIL] /etc/wsl.conf [boot] missing systemd=true"
    fi

    if [ "$has_cmd" -eq 1 ]; then
      echo "[OK] /etc/wsl.conf [boot] contains command = \"mount --make-rshared /\""
    else
      fail_exit "[FAIL] /etc/wsl.conf [boot] missing command = \"mount --make-rshared /\""
    fi

    if [ "$has_user" -eq 1 ]; then
      echo "[OK] /etc/wsl.conf [user] contains default=${target_user}"
    else
      fail_exit "[FAIL] /etc/wsl.conf [user] missing default=${target_user}"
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
  echo "=== [1] Verification Completed Successfully ==="
}

do_delete() {
  echo "=== Cleaning up custom sysctl limits ==="
  sudo rm -f /etc/sysctl.d/99-inotify.conf
  sudo sysctl --system >/dev/null 2>&1 || true
  echo "=== [1] Deletion Completed Successfully ==="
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