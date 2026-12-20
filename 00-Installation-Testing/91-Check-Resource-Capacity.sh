#!/usr/bin/env bash
# ================================================================================
#  [91] Cluster Resource, Memory & Storage Capacity Audit
#  Inspects kubectl top pod -A, kubectl get pvc -A, RAM/CPU/Disk Usage & Sizing
# ================================================================================
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

echo ""
echo "================================================================================"
echo " [1/3] Node & Pod Compute Utilization (kubectl top)"
echo "================================================================================"
kubectl top node 2>/dev/null || echo "[WARN] Node metrics unavailable (metrics-server may be warming up)."
echo ""
kubectl top pod -A --sort-by=memory 2>/dev/null || echo "[WARN] Pod metrics unavailable."

echo ""
echo "================================================================================"
echo " [2/3] Persistent Volume Claims & Storage Capacity (kubectl get pvc -A)"
echo "================================================================================"
kubectl get pvc -A 2>/dev/null || echo "[WARN] Unable to list PVCs."

echo ""
echo "================================================================================"
echo " [3/3] Host Memory, Pod Consumption & Disk Sizing Summary"
echo "================================================================================"
python3 - <<'PYEOF'
import os, re, subprocess, shutil

def run(cmd):
    p = subprocess.run(cmd, shell=True, text=True, capture_output=True)
    return p.stdout if p.returncode == 0 else ""

# 1. Host RAM from /proc/meminfo
mem_total_kb = mem_avail_kb = 0
with open("/proc/meminfo") as f:
    for line in f:
        if line.startswith("MemTotal:"):
            mem_total_kb = int(line.split()[1])
        elif line.startswith("MemAvailable:"):
            mem_avail_kb = int(line.split()[1])
mem_total_gb = mem_total_kb / (1024 * 1024)
mem_avail_gb = mem_avail_kb / (1024 * 1024)
mem_used_gb = mem_total_gb - mem_avail_gb
mem_pct = (mem_used_gb / mem_total_gb * 100.0) if mem_total_gb else 0.0

cpu_cores = os.cpu_count() or 1

# 2. Sum Pods CPU & Memory from kubectl top pod -A
pod_mem_mi = 0.0
pod_cpu_m = 0.0
top_out = run("kubectl top pod -A --no-headers")
for line in top_out.splitlines():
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
pod_cpu_cores = pod_cpu_m / 1000.0
pod_mem_pct = (pod_mem_gb / mem_total_gb * 100.0) if mem_total_gb else 0.0
pod_cpu_pct = (pod_cpu_cores / cpu_cores * 100.0) if cpu_cores else 0.0

# 3. PVC Capacity & Actual Disk Usage
pvc_cap_gi = 0.0
pvc_used_bytes = 0
pvc_lines = run("kubectl get pvc -A --no-headers").splitlines()
pvc_details = []
storage_root = "/var/lib/rancher/k3s/storage"
du_map = {}
for dline in run(f"sudo -n sh -c 'du -sb {storage_root}/* 2>/dev/null'").splitlines():
    dparts = dline.split(None, 1)
    if len(dparts) == 2 and dparts[0].isdigit():
        du_map[dparts[1]] = int(dparts[0])

for line in pvc_lines:
    parts = line.split()
    if len(parts) < 5:
        continue
    ns, name, status, vol, cap = parts[0], parts[1], parts[2], parts[3], parts[4]
    val = 0.0
    if cap.endswith("Gi"):
        val = float(cap[:-2])
    elif cap.endswith("Mi"):
        val = float(cap[:-2]) / 1024.0
    elif cap.endswith("Ti"):
        val = float(cap[:-2]) * 1024.0
    pvc_cap_gi += val

    # Check actual disk consumption for local-path volumes
    used_str = "Remote/JuiceFS"
    cand_dir = f"{storage_root}/{vol}_{ns}_{name}"
    if cand_dir in du_map:
        b = du_map[cand_dir]
        pvc_used_bytes += b
        used_str = f"{b / (1024**3):.2f} GiB ({b / (1024**2):.1f} MiB)"
    pvc_details.append((ns, name, cap, used_str))

disk = shutil.disk_usage("/")
disk_total_gb = disk.total / (1024**3)
disk_used_gb = disk.used / (1024**3)
disk_free_gb = disk.free / (1024**3)
disk_pct = (disk.used / disk.total * 100.0) if disk.total else 0.0

print(f" [RAM - WSL2 Host]  Used: {mem_used_gb:.2f} GB | Available: {mem_avail_gb:.2f} GB | Total: {mem_total_gb:.2f} GB ({mem_pct:.1f}%)")
print(f" [RAM - All Pods ]  Pods Sum: {pod_mem_gb:.2f} GB / {mem_total_gb:.2f} GB ({pod_mem_pct:.1f}%)")
print(f" [CPU - All Pods ]  Pods Sum: {pod_cpu_cores:.2f} Cores / {cpu_cores} vCPUs ({pod_cpu_pct:.1f}%)")
print("")
print(" [PVC Actual Usage Breakdown]:")
for ns, name, cap, ustr in pvc_details:
    print(f"   - {ns}/{name:<52} Provisioned: {cap:<6} | Actual Used: {ustr}")
pvc_used_gb = pvc_used_bytes / (1024**3)
pvc_pct = (pvc_used_gb / pvc_cap_gi * 100.0) if pvc_cap_gi else 0.0
print("")
print(f" [Storage - PVCs ]  Local-Path Used: {pvc_used_gb:.2f} GB / PVC Provisioned: {pvc_cap_gi:.2f} GB ({pvc_pct:.1f}%)")
print(f" [Storage - Disk ]  RootFS Used: {disk_used_gb:.1f} GB / Total Capacity: {disk_total_gb:.1f} GB ({disk_pct:.1f}%) | Free: {disk_free_gb:.1f} GB")
if os.path.isdir("/opt/models") and os.stat("/opt/models").st_dev != os.stat("/").st_dev:
    mdisk = shutil.disk_usage("/opt/models")
    m_tot = mdisk.total / (1024**3)
    m_used = mdisk.used / (1024**3)
    m_free = mdisk.free / (1024**3)
    m_pct = (mdisk.used / mdisk.total * 100.0) if mdisk.total else 0.0
    print(f" [Storage - Model]  /opt/models Used: {m_used:.1f} GB / Total Capacity: {m_tot:.1f} GB ({m_pct:.1f}%) | Free: {m_free:.1f} GB")
PYEOF