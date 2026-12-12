#!/usr/bin/env bash
# ================================================================================
#  [95] Implement Downloaded LLM & Audio Models into Cluster Configs
#  Updates:
#    - 16-LLaMAcpp-ROCm/My-LLaMAcpp-Config.yaml
#    - 17-RAG-Retrieval-Reranker/My-LLaMAcpp-Reranker-Config.yaml
#    - 18-LiteLLM-Gateway/My-LiteLLM-Config.yaml
#    - 19-Open-WebUI/My-Open-WebUI-Config.yaml
#    - 21-CrispASR-Audio/My-CrispASR-*-Config.yaml
# ================================================================================
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  [ -r "$HOME/.kube/config" ] && export KUBECONFIG="$HOME/.kube/config"
  [ -z "${KUBECONFIG:-}" ] && [ -r "/etc/rancher/k3s/k3s.yaml" ] && export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
fi

PY_SCRIPT=$(mktemp)
trap 'rm -f "$PY_SCRIPT"' EXIT
cat <<'PYEOF' > "$PY_SCRIPT"

import glob, os, re, subprocess

HOME = os.path.expanduser("~")
MODELS_DIR = "/opt/models"

CFG = {
    "llama": os.path.join(HOME, "16-LLaMAcpp-ROCm/My-LLaMAcpp-Config.yaml"),
    "rerank": os.path.join(HOME, "17-RAG-Retrieval-Reranker/My-LLaMAcpp-Reranker-Config.yaml"),
    "litellm": os.path.join(HOME, "18-LiteLLM-Gateway/My-LiteLLM-Config.yaml"),
    "openwebui": os.path.join(HOME, "19-Open-WebUI/My-Open-WebUI-Config.yaml"),
    "crispasr": (sorted(glob.glob(os.path.join(HOME, "21-CrispASR-Audio/My-CrispASR-*-Config.yaml"))) or [""])[0],
}

def read_f(p):
    return open(p, encoding="utf-8").read() if p and os.path.isfile(p) else ""

def write_f(p, text):
    if not p: return
    with open(p, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)

def run_cmd(cmd, timeout=10):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode == 0, (r.stdout or r.stderr).strip()
    except Exception as e:
        return False, str(e)

def parse_ini_model(path):
    raw = read_f(path)
    m = re.search(r"^\s{4}\[(?!\*)([^\]]+)\]\s*\n((?:\s{4}.*\n?)*)", raw, re.M)
    if not m:
        return {"name": "", "model": "", "mmproj": "", "draft": "", "alias": ""}
    sec, body = m.group(1).strip(), m.group(2)
    get = lambda k: (re.search(rf"^\s*{k}\s*=\s*(.+)$", body, re.M) or [None, ""])[1].strip()
    return {"name": sec, "model": get("model"), "mmproj": get("mmproj"), "draft": get("model-draft"), "alias": get("alias")}

def parse_litellm():
    raw = read_f(CFG["litellm"])
    entries, cur = [], None
    for ln in raw.splitlines():
        if m := re.match(r"^\s*-\s*model_name:\s*[\"']?([^\"']+)[\"']?", ln):
            if cur: entries.append(cur)
            cur = {"name": m.group(1).strip(), "model": "", "base": "", "mode": ""}
        elif cur:
            if m2 := re.match(r"^\s*model:\s*[\"']?([^\"']+)[\"']?", ln): cur["model"] = m2.group(1).strip()
            if m3 := re.match(r"^\s*api_base:\s*[\"']?([^\"']+)[\"']?", ln): cur["base"] = m3.group(1).strip()
            if m4 := re.match(r"^\s*mode:\s*[\"']?([^\"']+)[\"']?", ln): cur["mode"] = m4.group(1).strip()
    if cur: entries.append(cur)
    wild = next((e for e in entries if e["name"] == "*"), {})
    tts = next((e for e in entries if e["mode"] == "audio_speech"), {})
    stt = next((e for e in entries if e["mode"] == "audio_transcription"), {})
    return wild, tts, stt

def parse_openwebui():
    raw = read_f(CFG["openwebui"])
    get = lambda k: (re.search(rf'^\s*{k}:\s*["\']?([^"\'\n]+)["\']?', raw, re.M) or [None, ""])[1].strip()
    return {
        "api": get("OPENAI_API_BASE_URLS"),
        "rerank": get("RAG_RERANKING_MODEL"),
        "tts": get("AUDIO_TTS_MODEL"),
        "stt": get("AUDIO_STT_MODEL"),
    }

def parse_crispasr():
    raw = read_f(CFG["crispasr"])
    get = lambda k: (re.search(rf'{k}\s*=\s*os\.getenv\("{k}",\s*"([^"]+)"\)', raw) or [None, ""])[1]
    return {
        "tts_id": get("TTS_MODEL_ID"), "tts_dir": get("KOKORO_ONNX_DIR"),
        "stt_id": get("STT_MODEL_ID"), "stt_dir": get("STT_MODEL_DIR"), "stt_file": get("STT_MODEL_FILE"),
    }

def pod_status(ns, grep_str=""):
    ok, out = run_cmd(["kubectl", "get", "pods", "-n", ns, "--no-headers"])
    if not ok or not out: return "N/A"
    lines = [l for l in out.splitlines() if grep_str in l]
    if not lines: return "NotFound"
    p = lines[0].split()
    return f"{p[2]} ({p[1]})"

def scan_models(exts=None, dirs_only=False):
    items = []
    if not os.path.isdir(MODELS_DIR): return items
    for d in sorted(os.listdir(MODELS_DIR)):
        full_d = os.path.join(MODELS_DIR, d)
        if not os.path.isdir(full_d) or "__" not in d: continue
        if dirs_only:
            items.append((full_d, d.replace("__", "/")))
            continue
        for root, _, files in os.walk(full_d):
            for fn in sorted(files):
                if fn.endswith(".aria2"): continue
                if exts and not fn.lower().endswith(exts): continue
                fp = os.path.join(root, fn)
                sz = os.path.getsize(fp) / (1024**3)
                items.append((fp, f"{d}/{fn}", f"{sz:.2f}GB"))
    return items

def pick_item(title, items, allow_none=False):
    print(f"\n--- {title} ---")
    if allow_none: print("  [0] None (Clear / Disable)")
    for i, it in enumerate(items, 1):
        label = f"{it[1]} ({it[2]})" if len(it) == 3 else f"{it[1]} -> {it[0]}"
        print(f"  [{i}] {label}")
    ans = input("Select number (Blank = Keep current): ").strip()
    if ans == "": return None
    if allow_none and ans == "0": return ""
    if ans.isdigit() and 1 <= int(ans) <= len(items): return items[int(ans) - 1][0]
    print("[WARN] Invalid choice, keeping current.")
    return None

def suggest_name(path):
    if not path: return ""
    stem = re.sub(r"\.gguf$", "", os.path.basename(path), flags=re.I)
    m = re.search(r"[-_]((?:IQ|Q)\d+_[A-Z0-9_]+|BF16|FP16|F16)$", stem, re.I)
    return f"{stem[:m.start()]} ({m.group(1)})" if m else stem

def show_dashboard():
    llm = parse_ini_model(CFG["llama"])
    rr = parse_ini_model(CFG["rerank"])
    lt_wild, lt_tts, lt_stt = parse_litellm()
    ow = parse_openwebui()
    ca = parse_crispasr()

    print("\n" + "=" * 86)
    print(" [95] Cluster LLM & Audio Model Manager")
    print("=" * 86)
    print(f" [1] Main LLM   : [{llm['name'] or 'NONE'}] (alias={llm['alias'] or 'NONE'})")
    print(f"                  {llm['model'] or '-'}\n")
    print(f" [2] Main mmproj: {llm['mmproj'] or '(Disabled)'}\n")
    print(f" [3] Main MTP   : {llm['draft'] or '(Disabled / Native MTP)'}\n")
    print(f" [4] Reranker   : [{rr['name'] or 'NONE'}] (alias={rr['alias'] or 'NONE'})")
    print(f"                  {rr['model'] or '-'}\n")
    print(f" [5] TTS Audio  : LiteLLM={lt_tts.get('name','NONE')} | CrispASR={ca['tts_id'] or 'NONE'}")
    print(f" [6] STT Audio  : LiteLLM={lt_stt.get('name','NONE')} | CrispASR={ca['stt_id'] or 'NONE'}")

    s_lt_llm = "OK" if (lt_wild.get("model") == "openai/*" and "llamacpp-rocm-svc" in lt_wild.get("base", "")) else "MISMATCH"
    s_tts = "OK" if (lt_tts.get("name") == ca["tts_id"] and lt_tts.get("model") == f"openai/{ca['tts_id']}") else "MISMATCH"
    s_stt = "OK" if (lt_stt.get("name") == ca["stt_id"] and lt_stt.get("model") == f"openai/{ca['stt_id']}") else "MISMATCH"
    s_ow_rr = "OK" if (ow["rerank"] in (rr["name"], rr["alias"], os.path.basename(rr["model"]))) else "MISMATCH"
    s_ow_aud = "OK" if (ow["tts"] == ca["tts_id"] and ow["stt"] == ca["stt_id"]) else "MISMATCH"

    print("-" * 86)
    print(" Config Sync & Runtime Status:\n")
    print(f"   LLaMAcpp  : Main Pod: {pod_status('llamacpp-rocm', 'llamacpp-rocm')} | Rerank Pod: {pod_status('llamacpp-rocm', 'reranker')}")
    print(f"   LiteLLM   : Config[Main*:{s_lt_llm}, TTS:{s_tts}, STT:{s_stt}] | Pod: {pod_status('litellm', 'litellm')}")
    print(f"   OpenWebUI : Config[Rerank:{s_ow_rr}, Audio:{s_ow_aud}] | Pod: {pod_status('open-webui')}")
    print(f"   CrispASR  : Config[TTS:{s_tts}, STT:{s_stt}] | Pod: {pod_status('crispasr')}")
    print("=" * 86)
    print()

def update_ini_section(path, sec_name, kv_list):
    raw = read_f(path)
    idx = re.search(r"^\s{4}\[(?!\*)[^\]]+\]", raw, re.M)
    head = raw[:idx.start()].rstrip() if idx else raw.rstrip()
    block = [f"    [{sec_name}]"] + [f"    {k} = {v}" for k, v in kv_list if v]
    write_f(path, head + "\n\n" + "\n".join(block) + "\n")

def update_litellm_audio(mode, model_id):
    raw = read_f(CFG["litellm"])
    if not raw: return
    pat = rf"(-\s*model_name:\s*)[^\n]+(\n\s*litellm_params:\n\s*model:\s*)[^\n]+((?:\n\s+[^\n]+)*?\n\s*model_info:\n\s*mode:\s*{mode})"
    raw = re.sub(pat, rf"\1{model_id}\2openai/{model_id}\3", raw, count=1)
    write_f(CFG["litellm"], raw)

def update_openwebui_kv(updates):
    raw = read_f(CFG["openwebui"])
    if not raw: return
    for k, v in updates.items():
        raw = re.sub(rf'^(\s*{k}:\s*).*$', f'\\1"{v}"', raw, flags=re.M)
    write_f(CFG["openwebui"], raw)

def apply_cluster(targets):
    if input("Apply ConfigMaps & restart deployments now? [y/N]: ").strip().lower() != "y":
        print("[SKIP] Cluster apply skipped.")
        return
    for cfg_key, ns, dep in targets:
        if CFG[cfg_key] and os.path.isfile(CFG[cfg_key]):
            subprocess.run(["kubectl", "apply", "-f", CFG[cfg_key]])
        if ns and dep:
            subprocess.run(["kubectl", "rollout", "restart", "deploy", "-n", ns, dep])

def config_main():
    cur = parse_ini_model(CFG["llama"])
    ggufs = scan_models(exts=(".gguf",))
    new_m = pick_item("1. Main Reasoning Model (.gguf)", [g for g in ggufs if not any(k in g[1].lower() for k in ("mmproj", "mtp", "draft", "rerank"))])
    new_mm = pick_item("2. Vision Projector (mmproj, Optional)", [g for g in ggufs if "mmproj" in g[1].lower()], allow_none=True)
    new_dr = pick_item("3. MTP Draft Model (Optional)", [g for g in ggufs if "mtp" in g[1].lower() or "draft" in g[1].lower()], allow_none=True)

    m_path = cur["model"] if new_m is None else new_m
    mm_path = cur["mmproj"] if new_mm is None else new_mm
    dr_path = cur["draft"] if new_dr is None else new_dr
    sugg_name = suggest_name(m_path) if new_m else (cur["name"] or suggest_name(m_path))

    print("\n--- Suggested Config [1]-[3] ---")
    print(f"  Display Name : [{sugg_name}]")
    print(f"  model        : {m_path}")
    print(f"  mmproj       : {mm_path or '(None)'}")
    print(f"  model-draft  : {dr_path or '(None)'}")
    print(f"  alias        : default")
    final_name = input(f"Custom Display Name (Blank = keep '{sugg_name}'): ").strip() or sugg_name

    if input("Write changes to My-LLaMAcpp-Config.yaml? [y/N]: ").strip().lower() != "y":
        print("[CANCELLED] No files modified.")
        return

    kv = [("model", m_path)]
    if mm_path: kv += [("mmproj", mm_path), ("mmproj-offload", "true")]
    if dr_path: kv += [("model-draft", dr_path)]
    kv += [("spec-type", "draft-mtp"), ("spec-draft-n-max", "3"), ("alias", "default"), ("load-on-startup", "true")]
    update_ini_section(CFG["llama"], final_name, kv)
    print("[OK] Config updated.")
    apply_cluster([("llama", "llamacpp-rocm", "llamacpp-rocm-deploy")])

def config_reranker():
    cur = parse_ini_model(CFG["rerank"])
    ggufs = scan_models(exts=(".gguf",))
    new_m = pick_item("4. Reranker Model (.gguf)", [g for g in ggufs if "rerank" in g[1].lower()] or ggufs)
    m_path = cur["model"] if new_m is None else new_m
    sugg_name = suggest_name(m_path) if new_m else (cur["name"] or suggest_name(m_path))

    print("\n--- Suggested Config [4] ---")
    print(f"  Display Name        : [{sugg_name}]")
    print(f"  model               : {m_path}")
    print(f"  alias               : reranker")
    print(f"  Open-WebUI Reranker : reranker")
    final_name = input(f"Custom Display Name (Blank = keep '{sugg_name}'): ").strip() or sugg_name

    if input("Write changes to Reranker & Open-WebUI configs? [y/N]: ").strip().lower() != "y":
        print("[CANCELLED] No files modified.")
        return

    update_ini_section(CFG["rerank"], final_name, [("model", m_path), ("alias", "reranker"), ("load-on-startup", "true")])
    update_openwebui_kv({"RAG_RERANKING_MODEL": "reranker"})
    print("[OK] Configs updated.")
    apply_cluster([("rerank", "llamacpp-rocm", "llamacpp-reranker-deploy"), ("openwebui", "open-webui", "open-webui-deploy")])

def config_audio():
    ca = parse_crispasr()
    dirs = scan_models(dirs_only=True)
    ggufs = scan_models(exts=(".gguf",))

    new_tts_dir = pick_item("5. TTS Model Directory (/opt/models/<owner>__<repo>)", dirs)
    new_stt_file = pick_item("6. STT Model File (.gguf)", ggufs)

    tts_dir = ca["tts_dir"] if new_tts_dir is None else new_tts_dir
    tts_id = os.path.basename(tts_dir).replace("__", "/") if new_tts_dir else ca["tts_id"]
    stt_dir = os.path.dirname(new_stt_file) if new_stt_file else ca["stt_dir"]
    stt_file = os.path.basename(new_stt_file) if new_stt_file else ca["stt_file"]
    stt_id = os.path.basename(stt_dir).replace("__", "/") if new_stt_file else ca["stt_id"]

    print("\n--- Suggested Config [5]-[6] ---")
    print(f"  TTS_MODEL_ID : {tts_id}  (dir: {tts_dir})")
    print(f"  STT_MODEL_ID : {stt_id}  (file: {stt_dir}/{stt_file})")

    if input("Write changes to CrispASR, LiteLLM & Open-WebUI configs? [y/N]: ").strip().lower() != "y":
        print("[CANCELLED] No files modified.")
        return

    raw = read_f(CFG["crispasr"])
    for k, v in [("TTS_MODEL_ID", tts_id), ("KOKORO_ONNX_DIR", tts_dir), ("STT_MODEL_ID", stt_id), ("STT_MODEL_DIR", stt_dir), ("STT_MODEL_FILE", stt_file)]:
        raw = re.sub(rf'({k}\s*=\s*os\.getenv\("{k}",\s*")[^"]+("\))', rf"\g<1>{v}\g<2>", raw)
    write_f(CFG["crispasr"], raw)
    update_litellm_audio("audio_speech", tts_id)
    update_litellm_audio("audio_transcription", stt_id)
    update_openwebui_kv({"AUDIO_TTS_MODEL": tts_id, "AUDIO_STT_MODEL": stt_id})
    print("[OK] Configs updated.")
    apply_cluster([("crispasr", "crispasr", "crispasr-deploy"), ("litellm", "litellm", "litellm-deploy"), ("openwebui", "open-webui", "open-webui-deploy")])

def test_all():
    print("\n" + "=" * 86)
    print(" [7] Cluster Services, Pods & API Health Check")
    print("=" * 86)
    for ns in ("llamacpp-rocm", "litellm", "open-webui", "crispasr"):
        print(f"\n>>> Namespace: {ns}")
        ok, out = run_cmd(["kubectl", "get", "svc,pods", "-n", ns])
        print(out if ok else f"  [ERR] {out}")
    print("\n>>> API Endpoint Probes:")
    probes = [
        ("LLaMAcpp Main", "http://llamacpp-rocm-svc.llamacpp-rocm.svc:8080/health"),
        ("LLaMAcpp Rerank", "http://llamacpp-reranker-svc.llamacpp-rocm.svc:8081/health"),
        ("LiteLLM Health", "http://litellm-svc.litellm.svc:4000/health/liveliness"),
        ("CrispASR Health", "http://crispasr-svc.crispasr.svc:8000/health"),
    ]
    for label, url in probes:
        ok, out = run_cmd(["kubectl", "run", "--rm", "-i", "--restart=Never", "probe-tmp", "--image=curlimages/curl:8.5.0", "--", "-fsS", "-m", "5", url], timeout=20)
        print(f"  - {label:16s}: [{'OK' if ok else 'FAIL'}] {out[:100]}")
    input("\nPress Enter to return...")

try:
    while True:
        show_dashboard()
        print(" Options: [1]-[3] Main/Vision/MTP  [4] Reranker  [5]-[6] TTS/STT  [7] Test All  [Blank to Quit]")
        ch = input(" Select: ").strip()
        if ch == "": break
        elif ch in ("1", "2", "3"): config_main()
        elif ch == "4": config_reranker()
        elif ch in ("5", "6"): config_audio()
        elif ch == "7": test_all()
        else: print("[WARN] Invalid option.")
except (EOFError, KeyboardInterrupt):
    print()

PYEOF
python3 "$PY_SCRIPT"