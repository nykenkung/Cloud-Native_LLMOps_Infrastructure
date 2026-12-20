#!/usr/bin/env bash

if [ -z "$KUBECONFIG" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

get_script() {
  local num=$1
  case "$num" in
    1)  echo "01-Hardware-OS-Configuration.sh" ;;
    2)  echo "02-Kubernetes.sh" ;;
    3)  echo "03-Helm.sh" ;;
    4)  echo "04-AMD-ROCm-DXG.sh" ;;
    5)  echo "05-Ingress-Nginx.sh" ;;
    6)  echo "06-CloudNativePG.sh" ;;
    7)  echo "07-External-Secrets-Operator.sh" ;;
    8)  echo "08-Tailscale-Operator.sh" ;;
    9)  echo "09-Cloudflare-Tunnel.sh" ;;
    10) echo "10-Grafana-Prometheus-Stack.sh" ;;
    11) echo "11-JuiceFS-CSI-Driver.sh" ;;
    12) echo "12-ArgoCD-GitOps.sh" ;;
    13) echo "13-Falco-Security.sh" ;;
    14) echo "14-Valkey-Cache.sh" ;;
    15) echo "15-LLaMAcpp-ROCm.sh" ;;
    16) echo "16-KEDA-Autoscaler.sh" ;;
    17) echo "17-RAG-Retrieval-Reranker.sh" ;;
    18) echo "18-LiteLLM-Gateway.sh" ;;
    19) echo "19-Open-WebUI.sh" ;;
    20) echo "20-SearXNG-Crawl4AI.sh" ;;
    21) echo "21-CrispASR-Audio.sh" ;;
    22) echo "22-ComfyUI.sh" ;;
    23) echo "23-Hermes-Agent.sh" ;;
    *)  echo "" ;;
  esac
}

run_step() {
  local num=$1
  local mode="${2:-}"
  local script
  script=$(get_script "$num")
  echo ""
  if [ -n "$script" ] && [ -f "$SCRIPT_DIR/$script" ]; then
    if [ -n "$mode" ]; then
      if ! bash "$SCRIPT_DIR/$script" "$mode"; then
        echo -e "\n[FAILED] Step $num ($script $mode) returned an error."
        return 1
      fi
    else
      if ! bash "$SCRIPT_DIR/$script"; then
        echo -e "\n[FAILED] Step $num ($script) returned an error."
        return 1
      fi
    fi
  else
    echo -e "[ERROR] Script not found for step $num"
    return 1
  fi
  return 0
}

run_install_all() {
  echo ""
  echo "==================================================================================="
  echo " Running Full Install / Re-apply & Restart Pipeline (Steps 1 -> 23)"
  echo "==================================================================================="
  for i in $(seq 1 23); do
    echo ""
    echo ">>> [INSTALL/RESTART Step $i/23] Running $(get_script "$i")..."
    if ! run_step "$i"; then
      echo -e "\n[ABORT] Install/Restart failed at Step $i ($(get_script "$i"))."
      return 1
    fi
  done
  echo ""
  echo "==================================================================================="
  echo " [OK] Full Install / Re-apply & Restart Pipeline Completed Successfully!"
  echo "==================================================================================="
  return 0
}

run_test_all() {
  echo ""
  echo "==================================================================================="
  echo " Running Full Verification Pipeline (Steps 1 -> 23)"
  echo "==================================================================================="
  for i in $(seq 1 23); do
    echo ""
    echo ">>> [TEST Step $i/23] Running $(get_script "$i")..."
    if ! run_step "$i" "-test"; then
      echo -e "\n[ABORT] Verification failed at Step $i ($(get_script "$i"))."
      return 1
    fi
  done
  echo ""
  echo "==================================================================================="
  echo " [OK] Full Verification Pipeline Completed Successfully!"
  echo "==================================================================================="
  return 0
}

run_delete_all() {
  echo ""
  echo -e "[WARNING] This will DELETE Steps 23 down to 1 (including all K8s apps, Helm releases, and K3s cluster)!"
  echo -n "Type 'yes' to confirm full removal: "
  read -r confirm
  echo ""
  if [ "$confirm" != "yes" ]; then
    echo "Deletion cancelled."
    return 0
  fi

  echo "==================================================================================="
  echo " Running Full Deletion Pipeline (Steps 23 -> 1)"
  echo "==================================================================================="
  for i in $(seq 23 -1 1); do
    echo ""
    echo ">>> [DELETE Step $i/23] Running $(get_script "$i")..."
    run_step "$i" "-delete" || echo -e "[WARN] Step $i delete returned non-zero, continuing..."
  done
  echo ""
  echo "==================================================================================="
  echo " [OK] Full Deletion Pipeline (Steps 23 -> 1) Completed!"
  echo "==================================================================================="
  return 0
}

run_utility() {
  local num=$1
  local script=""
  case "$num" in
    90) script="90-Cluster-Maintenance.sh" ;;
    91) script="91-Check-Resource-Capacity.sh" ;;
    92) script="92-PostgreSQL-Valkey-CLI.sh" ;;
    93) script="93-Open-WebUI-Backup-Recovery.sh" ;;
    94) script="94-Download-LLM.sh" ;;
    95) script="95-Implement-LLM.sh" ;;
    96) script="96-LLM-Stream-Chat.sh" ;;
    97) script="97-Audio-TTS-STT.sh" ;;
    98) script="98-Enable-LLM-On-Off.sh" ;;
    99) script="99-Export-ESO-Secrets.sh" ;;
    100) script="100-Test-LLM-Benchmark.sh" ;;
    101) script="101-Test-AI-Stack-E2E.sh" ;;
    102) script="102-Test-Cluster-Security-Penetration.sh" ;;
    103) script="103-Test-RAG-Benchmark.sh" ;;
    104) script="104-Test-Concurrency-Throughput.sh" ;;
    105) script="105-Test-LongContext-NIAH-VRAM.sh" ;;
    106) script="106-Test-LLM-Guardrails-OWASP.sh" ;;
    107) script="107-Test-Storage-Persistence-Failover.sh" ;;
    108) script="108-Test-Firewall-Network-Boundary.sh" ;;
    109) script="109-Test-Supply-Chain-Security.sh" ;;
    110) script="110-Test-AI-Gateway-Resilience.sh" ;;
  esac

  echo ""
  if [ -n "$script" ] && [ -f "$SCRIPT_DIR/$script" ]; then
    if ! bash "$SCRIPT_DIR/$script"; then
      echo -e "\n[FAILED] $script returned an error."
      return 1
    fi
  else
    echo -e "[ERROR] Script not found: $script"
    return 1
  fi
  return 0
}

run_letter_action() {
  local token
  token=$(echo "$1" | tr '[:lower:]' '[:upper:]')
  local letter="${token:0:1}"
  local suffix="${token:1:1}"

  local mode="-test"
  case "$suffix" in
    "")  mode="-test" ;;
    "-") mode="-delete" ;;
    *)   return 1 ;;
  esac

  if [ "$letter" = "A" ]; then
    case "$mode" in
      -test)   run_test_all ;;
      -delete) run_delete_all ;;
    esac
    return $?
  fi

  local step=""
  case "$letter" in
    B) step=1 ;;  C) step=2 ;;  D) step=3 ;;  E) step=4 ;;  F) step=5 ;;
    G) step=6 ;;  H) step=7 ;;  I) step=8 ;;  J) step=9 ;;  K) step=10 ;;
    L) step=11 ;; M) step=12 ;; N) step=13 ;; O) step=14 ;; P) step=15 ;;
    Q) step=16 ;; R) step=17 ;; S) step=18 ;; T) step=19 ;; U) step=20 ;;
    V) step=21 ;; W) step=22 ;; X) step=23 ;; *) return 1 ;;
  esac

  run_step "$step" "$mode"
}

is_valid_task() {
  case "$1" in
    0|[1-9]|1[0-9]|2[0-3]|[a-xA-X]|[a-xA-X]-|9[0-9]|10[0-9]|110) return 0 ;;
    *) return 1 ;;
  esac
}

execute_single_task() {
  local task=$1
  case "$task" in
    0) run_install_all ;;
    [1-9]|1[0-9]|2[0-3]) run_step "$task" ;;
    [a-xA-X]|[a-xA-X]-) run_letter_action "$task" ;;
    9[0-9]|10[0-9]|110) run_utility "$task" ;;
  esac
}

run_task_queue() {
  local tasks=("$@")

  for t in "${tasks[@]}"; do
    if ! is_valid_task "$t"; then
      echo -e "\n[ERROR] Invalid option '$t'. Allowed: [0...23], [A...X], [A-...X-], [90...110]."
      return 1
    fi
  done

  local total=${#tasks[@]}
  local idx=1
  for t in "${tasks[@]}"; do
    if [ "$total" -gt 1 ]; then
      echo -e "\n>>> [Queue $idx/$total] Executing task: '$t'"
    fi
    if ! execute_single_task "$t"; then
      if [ "$total" -gt 1 ]; then
        echo -e "\n[QUEUE ABORTED] Stopped at task '$t' ($idx/$total) due to failure."
      fi
      return 1
    fi
    ((idx++))
  done
  return 0
}

print_cluster_resource_bar() {
  python3 - <<'PYEOF' 2>/dev/null || echo " [Cluster Status] Gathering live telemetry..."
import os, shutil, subprocess

def run(cmd):
    try:
        p = subprocess.run(cmd, shell=True, text=True, capture_output=True, timeout=4)
        return p.stdout if p.returncode == 0 else ""
    except Exception:
        return ""

mem_total_kb = 0
with open("/proc/meminfo") as f:
    for line in f:
        if line.startswith("MemTotal:"):
            mem_total_kb = int(line.split()[1])
            break
mem_total_gb = mem_total_kb / (1024 * 1024)
cpu_total = os.cpu_count() or 1

pod_mem_mi = 0.0
pod_cpu_m = 0.0
for line in run("kubectl top pod -A --no-headers").splitlines():
    parts = line.split()
    if len(parts) < 4:
        continue
    cpu_s, mem_s = parts[2], parts[3]
    if cpu_s.endswith("m"):
        pod_cpu_m += float(cpu_s[:-1])
    elif cpu_s.isdigit():
        pod_cpu_m += float(cpu_s) * 1000.0
    if mem_s.endswith("Mi"):
        pod_mem_mi += float(mem_s[:-2])
    elif mem_s.endswith("Gi"):
        pod_mem_mi += float(mem_s[:-2]) * 1024.0
    elif mem_s.endswith("Ki"):
        pod_mem_mi += float(mem_s[:-2]) / 1024.0

pod_mem_gb = pod_mem_mi / 1024.0
pod_cpu = pod_cpu_m / 1000.0
ram_pct = (pod_mem_gb / mem_total_gb * 100.0) if mem_total_gb else 0.0
cpu_pct = (pod_cpu / cpu_total * 100.0) if cpu_total else 0.0

disk = shutil.disk_usage("/")
disk_total_gb = disk.total / (1024 ** 3)
disk_used_gb = disk.used / (1024 ** 3)
disk_pct = (disk_used_gb / disk_total_gb * 100.0) if disk_total_gb else 0.0

print(
    f"RAM Usage: {pod_mem_gb:.2f} GB/{mem_total_gb:.2f} GB ({ram_pct:.1f}%), "
    f"CPU: {pod_cpu:.2f}/{cpu_total} Cores ({cpu_pct:.1f}%), "
    f"Disk: {disk_used_gb:.2f}/{disk_total_gb:.2f} GB ({disk_pct:.1f}%)"
)
PYEOF
}

show_menu() {
  echo "==================================================================================="
  echo " Install/Restart  |   Test  | Delete         Install/Restart  |   Test  | Delete"
  echo " [0] ALL           [A]Status [A-]Remove   [12] ArgoCD-GitOps   [M]Status [M-]Delete"
  echo " [1] HW-OS-Config  [B]Status [B-]Remove   [13] Falco-Security  [N]Status [N-]Delete"
  echo " [2] Kubernetes    [C]Status [C-]Remove   [14] Valkey-Cache    [O]Status [O-]Delete"
  echo " [3] Helm          [D]Status [D-]Remove   [15] LLaMAcpp-ROCm   [P]Status [P-]Delete"
  echo " [4] AMD-ROCm-DXG  [E]Status [E-]Remove   [16] KEDA-Autoscaler [Q]Status [Q-]Delete"
  echo " [5] Ingress-Nginx [F]Status [F-]Remove   [17] RAG-Reranker    [R]Status [R-]Delete"
  echo " [6] CloudNativePG [G]Status [G-]Remove   [18] LiteLLM-Gateway [S]Status [S-]Delete"
  echo " [7] ESO-Secrets   [H]Status [H-]Remove   [19] Open-WebUI      [T]Status [T-]Delete"
  echo " [8] Tailscale-Net [I]Status [I-]Remove   [20] SearXNG-Search  [U]Status [U-]Delete"
  echo " [9] CloudflareDNS [J]Status [J-]Remove   [21] CrispASR-Audio  [V]Status [V-]Delete"
  echo "[10] Grafana-Monit [K]Status [K-]Remove   [22] ComfyUI-ROCm    [W]Status [W-]Delete"
  echo "[11] JuiceFS-CSI   [L]Status [L-]Remove   [23] Hermes-Agent    [X]Status [X-]Delete"
  echo "-----------------------------------------------------------------------------------"
  echo "[90] Cluster Maintenance (K8s Audit)      [91] Check Pod RAM & PVC Capacity"
  echo "[92] PostgreSQL Vector DB & Valkey Cache  [93] Open-WebUI DB Backup & Recovery"
  echo "[94] Download LLM Models (Hugging Face)   [95] Implement LLM (Models & Configs)"
  echo "[96] Interactive LLM Stream Chat CLI      [97] Text-To-Speech / Speech-To-Text"
  echo "[98] Enable LLM On/Off (Free RAM/VRAM)    [99] Export ESO Secrets (GCP JSON)"
  echo "-----------------------------------------------------------------------------------"
  echo "[100] Test LLM Benchmark: Coding Agent, General Agent, Knowledge, STEM"
  echo "[101] Test AI Stack E2E: CNPG pgvector, llama.cpp, LiteLLM, WebUI & CF Tunnel"
  echo "[102] Test Cluster Security & Penetration: RBAC, PSS, ESO, NetPol & Live Falco"
  echo "[103] Test RAG Benchmark: pgvector Cosine, /v1/rerank & Hallucination Guard"
  echo "[104] Test Concurrency & Throughput: Burst Routing, P95/P99 TTFT, TPS & KEDA"
  echo "[105] Test Long-Context NIAH & VRAM: 4K~32K Recall Matrix & ROCm VRAM Monitor"
  echo "[106] Test LLM Guardrails OWASP: Direct/Indirect PI, Canary Leak & Output Guard"
  echo "[107] Test Storage & Failover: Live JuiceFS POSIX I/O, CNPG WAL & Chaos SLA"
  echo "[108] Test Firewall & Network Boundary: Host FW, Ports, Egress Policy & TLS"
  echo "[109] Test Supply-Chain Security: Image Digest, Trivy CVE, GGUF SHA256 & Pickle"
  echo "[110] Test AI Gateway Resilience: Anti-DoS Sponge Attack, Payload & Rate-Limit"
  echo ""
  print_cluster_resource_bar
  echo -n "Select one or more options (Example: 90 91 96) [Blank to Quit]: "
}

pause_before_menu() {
  echo ""
  for i in 3 2 1; do
    printf "\rReturning to menu in %d seconds... (Press Enter to skip) " "$i"
    if read -r -t 1 _; then
      break
    fi
  done
  echo -e "\n"
}

if [ "$#" -ge 1 ]; then
  if run_task_queue "$@"; then
    exit 0
  else
    exit 1
  fi
fi

while true; do
  show_menu
  read -r -a choices || { echo ""; exit 0; }
  if [ "${#choices[@]}" -eq 0 ]; then
    exit 0
  fi
  run_task_queue "${choices[@]}" || true
  pause_before_menu
done