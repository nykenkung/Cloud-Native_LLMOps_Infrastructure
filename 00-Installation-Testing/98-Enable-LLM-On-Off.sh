#!/usr/bin/env bash
set -uo pipefail

[ -z "${KUBECONFIG:-}" ] && [ -r "$HOME/.kube/config" ] && export KUBECONFIG="$HOME/.kube/config"
[ -z "${KUBECONFIG:-}" ] && [ -r "/etc/rancher/k3s/k3s.yaml" ] && export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"

# Colors
C_RST=$'\033[0m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'; C_RED=$'\033[31m'; C_DIM=$'\033[2m'; C_CYN=$'\033[36m'

# Workloads (1-indexed)
NS=(   "" "llamacpp-rocm"           "llamacpp-rocm"             "crispasr"           "comfyui")
DEP=(  "" "llamacpp-rocm-deploy"    "llamacpp-reranker-deploy"  "crispasr-deploy"    "comfyui-deploy")
LBL=(  "" "app=llamacpp-rocm"       "app=llamacpp-reranker"     "app=crispasr"       "app=comfyui")
NAME=( "" "LLM      (LLaMAcpp)"     "Reranker (LLaMAcpp)"       "CrispASR TTS & STT" "ComfyUI  T2I & T2V")
SHORT=("" "LLM"                     "Reranker"                  "CrispASR"           "ComfyUI")
KEYS=( "" "A"                       "B"                         "C"                  "D")

KEDA_NS="llamacpp-rocm"; KEDA_SO="llamacpp-rocm-scaler"
VRAM_TMP="/tmp/vram_$$.txt"; VRAM_PS_PID="/tmp/vram_ps_$$.pid"; VRAM_BG_PID=""
COMFY_IP=""

# Shared Host Flag Files (Live-read by ComfyUI Watchdog & GPU Proxy Sidecar)
GPU_PROXY_FLAG="/opt/comfyui/.gpu_proxy_enabled"
COMFY_FREE_FLAG="/opt/comfyui/.autofree_enabled"
COMFY_AUTO_FREE_MIN=10

read_flag() {
  local file="$1" default="${2:-1}" val=""
  if [ -r "$file" ]; then
    val=$(tr -d '[:space:]' < "$file" 2>/dev/null || echo "")
    [[ "$val" =~ ^[01]$ ]] && { echo "$val"; return; }
  fi
  printf '%s\n' "$default" > "$file" 2>/dev/null || true
  echo "$default"
}

write_flag() {
  local file="$1" val="$2"
  if [ -w "$file" ] || { [ ! -e "$file" ] && [ -w "$(dirname "$file")" ]; }; then
    printf '%s\n' "$val" > "$file"
  else
    printf '%s\n' "$val" | sudo tee "$file" >/dev/null
  fi
}

LINE_EQ=$(printf '=%.0s' {1..110})
LINE_DASH=$(printf -- '-%.0s' {1..110})

REP=("" "" "" "" "")
ST=("" "" "" "" "")
MEM=("" "" "" "" "")
VRAM=("" "" "" "" "")
VRAM_BYTES=(0 0 0 0 0)
POD_CACHE=("" "" "" "" "")
CG_CACHE_UID=("" "" "" "" "")
CG_CACHE_PATH=("" "" "" "" "")

cleanup() {
  [ -f "$VRAM_PS_PID" ] && kill "$(cat "$VRAM_PS_PID")" 2>/dev/null || true
  [ -n "$VRAM_BG_PID" ] && kill "$VRAM_BG_PID" 2>/dev/null || true
  rm -f "$VRAM_TMP" "${VRAM_TMP}.new" "$VRAM_PS_PID"
}
trap cleanup EXIT INT TERM

# --- Unified Byte Formatter (KB / MB / GB / TB, 1024-based matching Windows Task Manager) ---
fmt_bytes() {
  LC_NUMERIC=C awk -v b="${1:-0}" 'BEGIN {
    b += 0
    if (b < 0) b = 0
    if      (b >= 1099511627776) printf "%.2f TB", b / 1099511627776
    else if (b >= 1073741824)    printf "%.1f GB", b / 1073741824
    else if (b >= 1048576)       printf "%.1f MB", b / 1048576
    else                         printf "%.1f KB", b / 1024
  }'
}

fmt_pct() {
  LC_NUMERIC=C awk -v n="${1:-0}" -v d="${2:-0}" 'BEGIN {
    if (d <= 0) printf "0.0%%"
    else        printf "%.1f%%", (n * 100.0) / d
  }'
}

sanitize_int() {
  local v="${1:-0}"
  v="${v%%.*}"
  [[ "$v" =~ ^[0-9]+$ ]] && echo "$v" || echo "0"
}

find_pod_cgroup() {
  local idx="$1" uid="$2"
  local uid_us="${uid//-/_}" cg=""
  if [ "${CG_CACHE_UID[$idx]}" = "$uid" ] && [ -n "${CG_CACHE_PATH[$idx]}" ] && [ -r "${CG_CACHE_PATH[$idx]}/memory.stat" ]; then
    echo "${CG_CACHE_PATH[$idx]}"
    return
  fi
  for cg in \
    "/sys/fs/cgroup/kubepods.slice/kubepods-burstable.slice/kubepods-burstable-pod${uid_us}.slice" \
    "/sys/fs/cgroup/kubepods.slice/kubepods-besteffort.slice/kubepods-besteffort-pod${uid_us}.slice" \
    "/sys/fs/cgroup/kubepods.slice/kubepods-pod${uid_us}.slice" \
    "/sys/fs/cgroup/kubepods/burstable/pod${uid}" \
    "/sys/fs/cgroup/kubepods/besteffort/pod${uid}" \
    "/sys/fs/cgroup/kubepods/pod${uid}"; do
    if [ -r "${cg}/memory.stat" ]; then
      CG_CACHE_UID[$idx]="$uid"; CG_CACHE_PATH[$idx]="$cg"
      echo "$cg"; return
    fi
  done
  cg=$(find /sys/fs/cgroup -maxdepth 4 -type d \( -name "*${uid_us}*" -o -name "*${uid}*" \) 2>/dev/null | head -n 1 || true)
  if [ -n "$cg" ] && [ -r "${cg}/memory.stat" ]; then
    CG_CACHE_UID[$idx]="$uid"; CG_CACHE_PATH[$idx]="$cg"
    echo "$cg"; return
  fi
  echo ""
}

parse_rocm_log_vram() {
  local ns="$1" pod="$2"
  kubectl logs -n "$ns" "$pod" --all-containers=true 2>/dev/null | LC_NUMERIC=C awk '
    {
      l = tolower($0)
      if (l ~ /llama_model_load_from_file|srv[[:space:]]+load_model/) { sum = 0 }
      if (l ~ /(rocm|hip)[0-9]+.*buffer size/) {
        sub(/.*buffer size[^0-9]*/, "", l)
        v = l + 0
        if      (l ~ /^[0-9.]+[[:space:]]*t/) sum += v * 1099511627776
        else if (l ~ /^[0-9.]+[[:space:]]*g/) sum += v * 1073741824
        else if (l ~ /^[0-9.]+[[:space:]]*m/) sum += v * 1048576
        else if (l ~ /^[0-9.]+[[:space:]]*k/) sum += v * 1024
        else                                  sum += v * 1048576
      }
    }
    END { printf "%.0f\n", sum }
  '
}

scale_idx() {
  local i="$1" target="$2"
  if [ "$i" -eq 1 ]; then
    if [ "$target" -eq 0 ]; then
      echo "[ACTION] Stopping ${NAME[1]} (KEDA paused-replicas=0)..."
      kubectl annotate scaledobject "$KEDA_SO" -n "$KEDA_NS" autoscaling.keda.sh/paused-replicas="0" --overwrite >/dev/null
    else
      echo "[ACTION] Starting ${NAME[1]}..."
      kubectl annotate scaledobject "$KEDA_SO" -n "$KEDA_NS" autoscaling.keda.sh/paused-replicas- >/dev/null 2>&1 || true
      kubectl scale deploy/"${DEP[1]}" -n "${NS[1]}" --replicas=1 >/dev/null
    fi
  else
    echo "[ACTION] $([ "$target" -eq 0 ] && echo Stopping || echo Starting) ${NAME[$i]} (replicas=${target})..."
    kubectl scale deploy/"${DEP[$i]}" -n "${NS[$i]}" --replicas="$target" >/dev/null 2>&1 || true
  fi
}

toggle_idx() {
  local i="$1"
  if [[ "${ST[$i]}" =~ ^(ON|STARTING)$ ]]; then
    scale_idx "$i" 0
  else
    scale_idx "$i" 1
  fi
}

troubleshoot_idx() {
  local pick="$1" pod_cnt
  [[ "$pick" =~ ^[1-4]$ ]] || return
  echo -e "\n=== Pods: ${NAME[$pick]} (${NS[$pick]}) ==="
  kubectl get pods -n "${NS[$pick]}" -l "${LBL[$pick]}" -o wide
  echo -e "\n=== Recent Warnings ==="
  kubectl get events -n "${NS[$pick]}" --field-selector type=Warning --sort-by='.lastTimestamp' 2>/dev/null | tail -n 8 || true

  pod_cnt=$(kubectl get pods -n "${NS[$pick]}" -l "${LBL[$pick]}" --no-headers 2>/dev/null | wc -l)
  if [ "$pod_cnt" -eq 0 ]; then
    echo -e "\n(No pods found for ${NAME[$pick]})"
    read -r -p "Press Enter to return to menu..." _ || true
    return
  fi

  echo -e "\n=== Live Logs: ${NAME[$pick]} ${C_YLW}(Press Ctrl+C to stop stream)${C_RST} ==="
  trap ':' INT
  kubectl logs -f -n "${NS[$pick]}" -l "${LBL[$pick]}" --tail=50 --all-containers=true --max-log-requests=10 2>&1 || true
  trap cleanup EXIT INT TERM
  echo -e "\n${C_DIM}--- Log stream stopped ---${C_RST}"
  read -r -p "Press Enter to return to menu..." _ || true
}

# --- Start Background Windows GPU + Commit Monitor (DXGI LUID + Perf Counters + GlobalMemoryStatusEx) ---
echo "LOADING" > "$VRAM_TMP"
PS_SCRIPT=$(cat <<'EOF'
$ErrorActionPreference = 'SilentlyContinue'
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class WinMon {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct DESC {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string D;
    public uint V, I, S, R;
    public UIntPtr Ded, Sys, Shr;
    public uint LuidLow;
    public int  LuidHigh;
  }
  [ComImport, Guid("2411e7e1-12ac-4ccf-bd14-9798e8534dc0"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IA { void a(); void b(); void c(); void d(); void e(); [PreserveSig] int GetDesc(out DESC d); }
  [ComImport, Guid("7b7166ec-21c7-44ae-b21a-c9ae321ae369"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IF { void a(); void b(); void c(); void d(); [PreserveSig] int EnumAdapters(uint i, out IA a); }
  [DllImport("dxgi.dll")] static extern int CreateDXGIFactory(ref Guid g, out IF f);

  [StructLayout(LayoutKind.Sequential)]
  public struct MEMORYSTATUSEX {
    public uint dwLength; public uint dwMemoryLoad;
    public ulong ullTotalPhys; public ulong ullAvailPhys;
    public ulong ullTotalPageFile; public ulong ullAvailPageFile;
    public ulong ullTotalVirtual; public ulong ullAvailVirtual;
    public ulong ullAvailExtendedVirtual;
  }
  [DllImport("kernel32.dll", SetLastError = true)]
  [return: MarshalAs(UnmanagedType.Bool)]
  static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

  public static ulong[] BestGpu() {
    Guid g = new Guid("7b7166ec-21c7-44ae-b21a-c9ae321ae369"); IF f;
    if (CreateDXGIFactory(ref g, out f) != 0) return new ulong[] {0,0,0,0};
    ulong bd=0, bs=0; uint bl=0; int bh=0; uint i=0; IA a;
    while (f.EnumAdapters(i++, out a) == 0) {
      DESC d;
      if (a.GetDesc(out d) == 0 && d.V != 0x1414) {
        ulong dv=d.Ded.ToUInt64(), sv=d.Shr.ToUInt64();
        if (dv > bd || (dv == bd && sv > bs)) { bd=dv; bs=sv; bl=d.LuidLow; bh=d.LuidHigh; }
      }
      Marshal.ReleaseComObject(a);
    }
    Marshal.ReleaseComObject(f);
    return new ulong[] { bd, bs, (ulong)bl, (ulong)(uint)bh };
  }

  public static ulong[] MemCommit() {
    MEMORYSTATUSEX s = new MEMORYSTATUSEX();
    s.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
    if (!GlobalMemoryStatusEx(ref s)) return new ulong[] {0,0,0,0};
    return new ulong[] { s.ullTotalPhys, s.ullAvailPhys, s.ullTotalPageFile, s.ullAvailPageFile };
  }
}
"@

$gpu = [WinMon]::BestGpu()
$dMax = [double]$gpu[0]; $sMax = [double]$gpu[1]
$luidTag = if ($dMax -gt 0 -or $sMax -gt 0) { "luid_0x{0:x8}_0x{1:x8}" -f ([uint32]$gpu[3]), ([uint32]$gpu[2]) } else { "" }

while ($true) {
  $d = 0.0; $s = 0.0; $gc = 0.0; $mode = "ALL"
  $aSamples = @()
  try {
    $aSamples = (Get-Counter @('\GPU Adapter Memory(*)\Dedicated Usage', '\GPU Adapter Memory(*)\Shared Usage', '\GPU Adapter Memory(*)\Total Committed') -ErrorAction SilentlyContinue).CounterSamples
  } catch {}

  if ($aSamples.Count -gt 0) {
    $useA = $aSamples
    if ($luidTag) {
      $luidA = @($aSamples | Where-Object { $_.InstanceName -like "*$luidTag*" })
      if ($luidA.Count -gt 0) { $useA = $luidA; $mode = "LUID" }
    }
    $d  = (($useA | Where-Object Path -like '*\dedicated usage' | Measure-Object CookedValue -Sum).Sum)
    $s  = (($useA | Where-Object Path -like '*\shared usage'    | Measure-Object CookedValue -Sum).Sum)
    $gc = (($useA | Where-Object Path -like '*\total committed' | Measure-Object CookedValue -Sum).Sum)
    if ($null -eq $d)  { $d  = 0.0 }
    if ($null -eq $s)  { $s  = 0.0 }
    if ($null -eq $gc) { $gc = 0.0 }
    if ($gc -le 0.0)   { $gc = $d + $s }
  }

  $wslDed = 0.0; $wslShr = 0.0; $otherDed = 0.0; $otherShr = 0.0
  $pSamples = @()
  try {
    $pSamples = (Get-Counter @('\GPU Process Memory(*)\Dedicated Usage', '\GPU Process Memory(*)\Shared Usage') -ErrorAction SilentlyContinue).CounterSamples
  } catch {}

  if ($pSamples.Count -gt 0) {
    $useP = if ($mode -eq "LUID") { @($pSamples | Where-Object { $_.InstanceName -like "*$luidTag*" }) } else { $pSamples }
    $wslPids = @{}
    foreach ($p in (Get-Process -Name 'vmmemWSL','vmmem','vmwp' -ErrorAction SilentlyContinue)) { $wslPids[$p.Id] = $true }
    foreach ($sp in $useP) {
      if ($sp.InstanceName -match '^pid_(\d+)_') {
        $procId = [int]$Matches[1]
        $val = [double]$sp.CookedValue
        if ($sp.Path -like '*\dedicated usage') {
          if ($wslPids.ContainsKey($procId)) { $wslDed += $val }
          elseif ($procId -ne 0 -and $procId -ne 4) { $otherDed += $val }
        } elseif ($sp.Path -like '*\shared usage') {
          if ($wslPids.ContainsKey($procId)) { $wslShr += $val }
          elseif ($procId -ne 0 -and $procId -ne 4) { $otherShr += $val }
        }
      }
    }
  }
  $estWslDed = [Math]::Max(0.0, $d - $otherDed)
  if ($wslDed -lt ($estWslDed * 0.8) -and $estWslDed -gt 67108864.0) { $wslDed = $estWslDed }
  $estWslShr = [Math]::Max(0.0, $s - $otherShr)
  if ($wslShr -lt ($estWslShr * 0.8) -and $estWslShr -gt 67108864.0) { $wslShr = $estWslShr }

  $wm = [WinMon]::MemCommit()
  $cMax = [double]$wm[2]; $cFree = [double]$wm[3]; $cUsed = [Math]::Max(0.0, $cMax - $cFree)

  [Console]::Out.WriteLine(("{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}|{9}|{10}" -f `
    [int64]$d, [int64]$dMax, [int64]$s, [int64]$sMax, [int64]$gc, `
    [int64]$cUsed, [int64]$cMax, [int64]$cFree, [int64]$wslDed, [int64]$wslShr, $mode))
  [Console]::Out.Flush()
  Start-Sleep -Seconds 5
}
EOF
)
{ powershell.exe -NoProfile -NonInteractive -Command "$PS_SCRIPT" 2>/dev/null & echo $! > "$VRAM_PS_PID"; wait; } \
  | while IFS= read -r line; do printf '%s\n' "${line%$'\r'}" > "${VRAM_TMP}.new" && mv -f "${VRAM_TMP}.new" "$VRAM_TMP"; done &
VRAM_BG_PID=$!

# --- Main Loop (Auto-refresh every 5s) ---
clear
while true; do
  KEDA_PAUSED=$(kubectl get scaledobject "$KEDA_SO" -n "$KEDA_NS" -o jsonpath='{.metadata.annotations.autoscaling\.keda\.sh/paused-replicas}' 2>/dev/null || echo "")
  DEP_SNAP=$(kubectl get deploy -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.spec.replicas}{"|"}{.status.readyReplicas}{"\n"}{end}' 2>/dev/null || echo "")
  POD_SNAP=$(kubectl get pods -A --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.metadata.uid}{"|"}{.metadata.labels.app}{"\n"}{end}' 2>/dev/null || echo "")
  TOP_SNAP=""

  # Live-read [9] & [0] flags
  GPU_PROXY_ENABLED=$(read_flag "$GPU_PROXY_FLAG" 1)
  COMFY_AUTO_FREE_ENABLED=$(read_flag "$COMFY_FREE_FLAG" 1)

  # Parse Windows GPU + Commit telemetry
  RAW_WIN=$(cat "$VRAM_TMP" 2>/dev/null || echo "LOADING")
  D_USED=0; D_MAX=0; S_USED=0; S_MAX=0; G_CMT=0
  C_USED=0; C_MAX=0; C_FREE=0; WSL_GPU_DED=0; WSL_GPU_SHR=0; GPU_MODE=""
  if [[ "$RAW_WIN" == *"|"* ]]; then
    IFS='|' read -r D_USED D_MAX S_USED S_MAX G_CMT C_USED C_MAX C_FREE WSL_GPU_DED WSL_GPU_SHR GPU_MODE <<< "$RAW_WIN"
    D_USED=$(sanitize_int "$D_USED"); D_MAX=$(sanitize_int "$D_MAX")
    S_USED=$(sanitize_int "$S_USED"); S_MAX=$(sanitize_int "$S_MAX")
    G_CMT=$(sanitize_int "$G_CMT")
    C_USED=$(sanitize_int "$C_USED"); C_MAX=$(sanitize_int "$C_MAX"); C_FREE=$(sanitize_int "$C_FREE")
    WSL_GPU_DED=$(sanitize_int "$WSL_GPU_DED"); WSL_GPU_SHR=$(sanitize_int "$WSL_GPU_SHR")
    GPU_SUFFIX=$([ "$GPU_MODE" = "LUID" ] && echo "" || echo " (All GPUs)")
    GPU_LINE="Dedicated $(fmt_bytes "$D_USED") / $(fmt_bytes "$D_MAX") ($(fmt_pct "$D_USED" "$D_MAX")) | Shared $(fmt_bytes "$S_USED") / $(fmt_bytes "$S_MAX") ($(fmt_pct "$S_USED" "$S_MAX")) | Committed $(fmt_bytes "$G_CMT")${GPU_SUFFIX}"
    CMT_LINE="$(fmt_bytes "$C_USED") / $(fmt_bytes "$C_MAX") ($(fmt_pct "$C_USED" "$C_MAX")) | Free $(fmt_bytes "$C_FREE")"
  else
    GPU_LINE="Loading..."
    CMT_LINE="Loading..."
  fi

  # Parse WSL2 Host Memory from /proc/meminfo
  read -r WSL_USED WSL_TOT WSL_CACHE WSL_AVAIL <<< "$(awk '
    /^MemTotal:/     { tot = $2 * 1024 }
    /^MemAvailable:/ { avail = $2 * 1024 }
    /^Buffers:/      { buf = $2 * 1024 }
    /^Cached:/       { cached = $2 * 1024 }
    /^SReclaimable:/ { srec = $2 * 1024 }
    END {
      used = (tot > avail) ? (tot - avail) : 0
      cache = buf + cached + srec
      printf "%.0f %.0f %.0f %.0f\n", used, tot, cache, avail
    }' /proc/meminfo)"
  WSL_RAM_LINE="$(fmt_bytes "$WSL_USED") / $(fmt_bytes "$WSL_TOT") ($(fmt_pct "$WSL_USED" "$WSL_TOT")) | Cache $(fmt_bytes "$WSL_CACHE") | Available $(fmt_bytes "$WSL_AVAIL")"

  # Evaluate workload [1]-[4] state & Pod RAM
  for i in 1 2 3 4; do
    REP[$i]=$(awk -F'|' -v ns="${NS[$i]}" -v d="${DEP[$i]}" '$1==ns && $2==d {print ($4==""?0:$4)"/"($3==""?0:$3); f=1; exit} END{if(!f) print "-/-"}' <<< "$DEP_SNAP")
    r="${REP[$i]%/*}"; s="${REP[$i]#*/}"
    if [ "${REP[$i]}" = "-/-" ]; then ST[$i]="NOT FOUND"
    elif [ "$i" -eq 1 ] && [ "$KEDA_PAUSED" = "0" ]; then [ "$r" != "0" ] && ST[$i]="STOPPING" || ST[$i]="OFF (Paused)"
    elif [ "$s" = "0" ]; then [ "$r" != "0" ] && ST[$i]="STOPPING" || ST[$i]="OFF (Closed)"
    elif [ "$r" = "$s" ]; then ST[$i]="ON"
    else ST[$i]="STARTING"
    fi

    app_val="${LBL[$i]#app=}"
    matched_pods=$(awk -F'|' -v ns="${NS[$i]}" -v app="$app_val" -v pref="${DEP[$i]}-" \
      '$1==ns && ($4==app || index($2,pref)==1) {print $2 "|" $3}' <<< "$POD_SNAP")

    if [ -z "$matched_pods" ]; then
      MEM[$i]=""
      CG_CACHE_UID[$i]=""; CG_CACHE_PATH[$i]=""
      continue
    fi

    anon_sum=0; file_sum=0; cg_ok=0
    while IFS='|' read -r pname puid; do
      [ -z "$puid" ] && continue
      cg_dir=$(find_pod_cgroup "$i" "$puid")
      if [ -n "$cg_dir" ] && [ -r "${cg_dir}/memory.stat" ]; then
        read -r pa pf <<< "$(awk '$1=="anon"{a=$2} $1=="file"{f=$2} END{printf "%.0f %.0f\n", a+0, f+0}' "${cg_dir}/memory.stat")"
        anon_sum=$((anon_sum + $(sanitize_int "$pa")))
        file_sum=$((file_sum + $(sanitize_int "$pf")))
        cg_ok=1
      fi
    done <<< "$matched_pods"

    if [ "$cg_ok" -eq 1 ]; then
      MEM[$i]="$(fmt_bytes "$anon_sum") ($(fmt_bytes "$file_sum"))"
    else
      [ -z "$TOP_SNAP" ] && TOP_SNAP=$(kubectl top pod -A --no-headers 2>/dev/null || echo "")
      top_b=$(awk -v ns="${NS[$i]}" -v p="${DEP[$i]}-" '
        $1==ns && index($2,p)==1 {
          v = $4 + 0
          if      ($4 ~ /Ti$/) b += v * 1099511627776
          else if ($4 ~ /Gi$/) b += v * 1073741824
          else if ($4 ~ /Mi$/) b += v * 1048576
          else if ($4 ~ /Ki$/) b += v * 1024
          else                 b += v
        }
        END { printf "%.0f\n", b+0 }' <<< "$TOP_SNAP")
      top_b=$(sanitize_int "$top_b")
      [ "$top_b" -gt 0 ] && MEM[$i]="~$(fmt_bytes "$top_b")" || MEM[$i]="Unavailable"
    fi
  done

  # [1]-[2] LLaMAcpp VRAM
  for i in 1 2; do
    app_val="${LBL[$i]#app=}"
    pod=$(awk -F'|' -v ns="${NS[$i]}" -v app="$app_val" -v pref="${DEP[$i]}-" \
      '$1==ns && ($4==app || index($2,pref)==1) {print $2; exit}' <<< "$POD_SNAP")
    if [ -n "$pod" ]; then
      if [ "${POD_CACHE[$i]}" != "$pod" ] || [ "${VRAM_BYTES[$i]}" -eq 0 ]; then
        vb=$(sanitize_int "$(parse_rocm_log_vram "${NS[$i]}" "$pod")")
        VRAM_BYTES[$i]="$vb"
        if [ "$vb" -gt 0 ]; then
          POD_CACHE[$i]="$pod"
          VRAM[$i]="~$(fmt_bytes "$vb") (Estimated)"
        else
          VRAM[$i]=$([ "${ST[$i]}" = "STARTING" ] && echo "Loading..." || echo "0.0 KB (Unknown)")
        fi
      fi
    else
      POD_CACHE[$i]=""; VRAM_BYTES[$i]=0; VRAM[$i]=""
    fi
  done

  # [4] ComfyUI VRAM (cross-check /system_stats + real WSL2 DXG Dedicated VRAM)
  comfy_pod=$(awk -F'|' -v ns="${NS[4]}" -v app="${LBL[4]#app=}" -v pref="${DEP[4]}-" \
    '$1==ns && ($4==app || index($2,pref)==1) {print $2; exit}' <<< "$POD_SNAP")
  if [ -n "$comfy_pod" ]; then
    STATS_JSON=""
    [ -n "$COMFY_IP" ] && STATS_JSON=$(curl -fsS --max-time 1 "http://${COMFY_IP}:8188/system_stats" 2>/dev/null || echo "")
    if [ -z "$STATS_JSON" ]; then
      COMFY_IP=$(kubectl get svc -n "${NS[4]}" comfyui-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
      [ -n "$COMFY_IP" ] && STATS_JSON=$(curl -fsS --max-time 1 "http://${COMFY_IP}:8188/system_stats" 2>/dev/null || echo "")
    fi

    V_TOT=0; V_FREE=0; T_TOT=0
    if [ -n "$STATS_JSON" ]; then
      read -r V_TOT V_FREE T_TOT <<< "$(jq -r '.devices[0] | "\(.vram_total // 0) \(.vram_free // 0) \(.torch_vram_total // 0)"' <<< "$STATS_JSON" 2>/dev/null || echo "0 0 0")"
      V_TOT=$(sanitize_int "$V_TOT"); V_FREE=$(sanitize_int "$V_FREE"); T_TOT=$(sanitize_int "$T_TOT")
    fi

    SYS_USED=$(( V_TOT > V_FREE ? V_TOT - V_FREE : 0 ))
    API_USED=$(( SYS_USED > T_TOT ? SYS_USED : T_TOT ))
    OTHER_GPU=$(( VRAM_BYTES[1] + VRAM_BYTES[2] ))
    DXG_COMFY=$(( WSL_GPU_DED > OTHER_GPU ? WSL_GPU_DED - OTHER_GPU : 0 ))
    SHOW_USED=$(( DXG_COMFY > API_USED ? DXG_COMFY : API_USED ))
    VRAM_BYTES[4]="$SHOW_USED"

    if [ "$V_TOT" -gt 0 ]; then
      VRAM[4]="$(fmt_bytes "$SHOW_USED") / $(fmt_bytes "$V_TOT") ($(fmt_pct "$SHOW_USED" "$V_TOT"))"
    elif [ "$SHOW_USED" -gt 0 ]; then
      VRAM[4]="$(fmt_bytes "$SHOW_USED")"
    else
      VRAM[4]="Starting..."
    fi
  else
    VRAM_BYTES[4]=0; VRAM[4]=""
  fi

  # [3] CrispASR VRAM
  crisp_pod=$(awk -F'|' -v ns="${NS[3]}" -v app="${LBL[3]#app=}" -v pref="${DEP[3]}-" \
    '$1==ns && ($4==app || index($2,pref)==1) {print $2; exit}' <<< "$POD_SNAP")
  if [ -n "$crisp_pod" ]; then
    if [ "${POD_CACHE[3]}" != "$crisp_pod" ] || [ "${VRAM_BYTES[3]}" -eq 0 ]; then
      vb=$(sanitize_int "$(parse_rocm_log_vram "${NS[3]}" "$crisp_pod")")
      if [ "$vb" -gt 0 ]; then
        POD_CACHE[3]="$crisp_pod"; VRAM_BYTES[3]="$vb"
        VRAM[3]="~$(fmt_bytes "$vb") (Estimated)"
      elif [ -z "$comfy_pod" ]; then
        other_g=$(( VRAM_BYTES[1] + VRAM_BYTES[2] ))
        rem_g=$(( WSL_GPU_DED > other_g ? WSL_GPU_DED - other_g : 0 ))
        if [ "$rem_g" -gt 67108864 ]; then
          VRAM_BYTES[3]="$rem_g"
          VRAM[3]="~$(fmt_bytes "$rem_g") (GPU)"
        else
          VRAM_BYTES[3]=0
          VRAM[3]="0.0 KB (CPU)"
        fi
      else
        VRAM_BYTES[3]=0
        VRAM[3]="0.0 KB (Shared)"
      fi
    fi
  else
    POD_CACHE[3]=""; VRAM_BYTES[3]=0; VRAM[3]=""
  fi

  # Build dynamic [A]-[D], [9], [0] labels
  ACT_STR=("" "" "" "" "")
  for i in 1 2 3 4; do
    case "${ST[$i]}" in
      ON)       ACT_STR[$i]="[${KEYS[$i]}] Stop ${SHORT[$i]} (ON)" ;;
      STARTING) ACT_STR[$i]="[${KEYS[$i]}] Stop ${SHORT[$i]} (START)" ;;
      STOPPING) ACT_STR[$i]="[${KEYS[$i]}] Start ${SHORT[$i]} (STOP)" ;;
      *)        ACT_STR[$i]="[${KEYS[$i]}] Start ${SHORT[$i]} (OFF)" ;;
    esac
  done

  if [ "$GPU_PROXY_ENABLED" -eq 1 ]; then
    GPU_PROXY_TAG="${C_GRN}ON${C_RST} (${GPU_PROXY_FLAG})"
  else
    GPU_PROXY_TAG="${C_DIM}OFF${C_RST}"
  fi

  if [ "$COMFY_AUTO_FREE_ENABLED" -eq 1 ]; then
    AUTO_FREE_TAG="${C_GRN}ON${C_RST} (${COMFY_FREE_FLAG})"
  else
    AUTO_FREE_TAG="${C_DIM}OFF${C_RST}"
  fi

  # Render (110 columns max, fits cleanly inside standard 120-column Windows Terminal)
  printf '\033[H\033[J'
  echo "${LINE_EQ}"
  echo " ${C_CYN}[98] Enable LLM / Image / Video Models On/Off${C_RST}"
  echo " WSL2 Memory    : ${WSL_RAM_LINE}"
  echo " GPU Memory     : ${GPU_LINE}"
  echo " Windows Commit : ${CMT_LINE}"
  echo " KEDA Scaler    : ${KEDA_SO} (paused-replicas: ${KEDA_PAUSED:-unset})"
  echo "${LINE_EQ}"
  printf " %-30s | %-12s | %-5s | %-20s | %s\n" "Workload" "State" "Ready" "RAM Used (Cache)" "GPU Memory (VRAM)"
  echo "${LINE_DASH}"
  for i in 1 2 3 4; do
    case "${ST[$i]}" in
      ON)          col="$C_GRN" ;;
      STARTING)    col="$C_YLW" ;;
      STOPPING)    col="$C_YLW" ;;
      "NOT FOUND") col="$C_RED" ;;
      *)           col="$C_DIM" ;;
    esac
    printf " [%d] %-26s | %s%-12s%s |  %-4s | %-20s | %s\n" \
      "$i" "${NAME[$i]}" "$col" "${ST[$i]}" "$C_RST" "${REP[$i]}" "${MEM[$i]}" "${VRAM[$i]}"
  done
  echo "${LINE_DASH}"
  echo ""
  printf " Check Status: %-22s %-25s %-25s %s\n" "[1] Check LLM" "[2] Check Reranker" "[3] Check CrispASR" "[4] Check ComfyUI"
  printf " Start / Stop: %-22s %-25s %-25s %s\n" "${ACT_STR[1]}" "${ACT_STR[2]}" "${ACT_STR[3]}" "${ACT_STR[4]}"
  echo ""
  echo " [5] Start     [1]-[3]     [6] Stop     [1]-[3]"
  echo " [7] Start ALL [1]-[4]     [8] Stop ALL [1]-[4]"
  echo ""
  echo " [9] LLaMAcpp-ROCm & ComfyUI GPU Proxy: ${GPU_PROXY_TAG}"
  echo " [0] ComfyUI will release GPU Memory every ${COMFY_AUTO_FREE_MIN} minutes: ${AUTO_FREE_TAG}"
  echo ""

  rc=0; choice=""
  read -r -t 5 -p "Select option (Blank to Quit): " choice || rc=$?
  [ "$rc" -gt 128 ] && continue
  { [ "$rc" -ne 0 ] || [ -z "$choice" ]; } && echo "" && break

  case "${choice,,}" in
    [1-4]) troubleshoot_idx "$choice" ;;
    a)     toggle_idx 1 ;;
    b)     toggle_idx 2 ;;
    c)     toggle_idx 3 ;;
    d)     toggle_idx 4 ;;
    5)     for i in 1 2 3;   do scale_idx "$i" 1; done ;;
    6)     for i in 1 2 3;   do scale_idx "$i" 0; done ;;
    7)     for i in 1 2 3 4; do scale_idx "$i" 1; done ;;
    8)     for i in 1 2 3 4; do scale_idx "$i" 0; done ;;
    9)
      if [ "$GPU_PROXY_ENABLED" -eq 1 ]; then
        write_flag "$GPU_PROXY_FLAG" 0
      else
        write_flag "$GPU_PROXY_FLAG" 1
      fi
      ;;
    0)
      if [ "$COMFY_AUTO_FREE_ENABLED" -eq 1 ]; then
        write_flag "$COMFY_FREE_FLAG" 0
      else
        write_flag "$COMFY_FREE_FLAG" 1
      fi
      ;;
    *) echo "[ERROR] Invalid choice: $choice"; sleep 1 ;;
  esac
done