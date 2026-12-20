#!/usr/bin/env bash
# ================================================================================
#  [95] Implement Downloaded LLM & Audio Models into Cluster Configs
#  Updates:
#    - 15-LLaMAcpp-ROCm/My-LLaMAcpp-Config.yaml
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
    "llama": os.path.join(HOME, "15-LLaMAcpp-ROCm/My-LLaMAcpp-Config.yaml"),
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
        return {"name": "", "model": "", "mmproj": "", "draft-mtp": "", "lora": "", "lora_scale": "", "alias": ""}
    sec, body = m.group(1).strip(), m.group(2)
    get = lambda k: (re.search(rf"^\s*{k}\s*=\s*(.+)$", body, re.M) or [None, ""])[1].strip()
    lora_raw = get("lora-scaled")
    if lora_raw:
        if ":" in lora_raw:
            lora_path, lora_scale = lora_raw.rsplit(":", 1)
            lora_path, lora_scale = lora_path.strip(), lora_scale.strip()
        else:
            lora_path, lora_scale = lora_raw, ""
    else:
        lora_path, lora_scale = get("lora"), ""
    return {
        "name": sec,
        "model": get("model"),
        "mmproj": get("mmproj"),
        "draft-mtp": get("model-draft"),
        "lora": lora_path,
        "lora_scale": lora_scale,
        "alias": get("alias"),
    }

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
        "rerank_url": get("RAG_EXTERNAL_RERANKER_URL"),
        "tts": get("AUDIO_TTS_MODEL"),
        "tts_url": get("AUDIO_TTS_OPENAI_API_BASE_URL"),
        "stt": get("AUDIO_STT_MODEL"),
        "stt_url": get("AUDIO_STT_OPENAI_API_BASE_URL"),
    }

def parse_crispasr():
    raw = read_f(CFG["crispasr"])
    get = lambda k: (re.search(rf'{k}\s*=\s*os\.getenv\("{k}",\s*"([^"]+)"\)', raw) or [None, ""])[1]
    return {
        "tts_eng": get("TTS_ENGINE_NAME"),
        "tts_id": get("TTS_MODEL_ID"),
        "tts_dir": get("TTS_MODEL_DIR"),
        "tts_file": get("TTS_MODEL_FILE"),
        "stt_eng": get("STT_ENGINE_NAME"),
        "stt_id": get("STT_MODEL_ID"),
        "stt_dir": get("STT_MODEL_DIR"),
        "stt_file": get("STT_MODEL_FILE"),
    }

def pod_status(ns, grep_str=""):
    ok, out = run_cmd(["kubectl", "get", "pods", "-n", ns, "--no-headers"])
    if not ok or not out: return "N/A"
    lines = [l for l in out.splitlines() if grep_str in l]
    if not lines: return "NotFound"
    p = lines[0].split()
    return f"{p[2]} ({p[1]})"

def scan_models(exts=None):
    items = []
    if not os.path.isdir(MODELS_DIR): return items
    for d in sorted(os.listdir(MODELS_DIR)):
        full_d = os.path.join(MODELS_DIR, d)
        if not os.path.isdir(full_d) or "__" not in d: continue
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
        print(f"  [{i}] {it[1]} ({it[2]})")
    ans = input("Select number (Blank = Keep current): ").strip()
    if ans == "": return None
    if allow_none and ans == "0": return ""
    if ans.isdigit() and 1 <= int(ans) <= len(items): return items[int(ans) - 1][0]
    print("[WARN] Invalid choice, keeping current.")
    return None

def suggest_name(path):
    if not path: return ""
    stem = re.sub(r"(-\d{5}-of-\d{5})?\.(gguf|onnx)$", "", os.path.basename(path), flags=re.I)
    stem = re.sub(r"\s+", "_", stem)
    m = re.search(r"[-_]((?:UD-)?(?:IQ|Q)\d+_[A-Z0-9_]+|BF16|FP16|F16)$", stem, re.I)
    return f"{stem[:m.start()]}_({m.group(1)})" if m else stem

def show_dashboard():
    llm = parse_ini_model(CFG["llama"])
    rr = parse_ini_model(CFG["rerank"])
    lt_wild, lt_tts, lt_stt = parse_litellm()
    ow = parse_openwebui()
    ca = parse_crispasr()

    f_llama = os.path.basename(CFG["llama"])
    f_rerank = os.path.basename(CFG["rerank"])
    f_litellm = os.path.basename(CFG["litellm"])
    f_openwebui = os.path.basename(CFG["openwebui"])
    f_crispasr = os.path.basename(CFG["crispasr"]) or "My-CrispASR-Config.yaml"

    tts_full = os.path.join(ca["tts_dir"], ca["tts_file"]) if (ca["tts_dir"] and ca["tts_file"]) else (ca["tts_dir"] or "-")
    stt_full = os.path.join(ca["stt_dir"], ca["stt_file"]) if (ca["stt_dir"] and ca["stt_file"]) else (ca["stt_dir"] or "-")

    wild_name = f'"{lt_wild["name"]}"' if lt_wild.get("name") == "*" else (lt_wild.get("name") or "NONE")
    p_lt_main = f" ({f_litellm}) : "
    p_lt_sub = f"     ({f_litellm}): "

    if llm["lora"]:
        lora_key = "lora-scaled" if llm["lora_scale"] else "lora"
        lora_val = f"{llm['lora']}:{llm['lora_scale']}" if llm["lora_scale"] else f"{llm['lora']} (default 1.0)"
    else:
        lora_key = "lora"
        lora_val = "(Disabled)"

    print("\n" + "=" * 90)
    print(" [95] Cluster LLM & Audio Model Manager")
    print("=" * 90)
    print(f" Main LLM: [{llm['name'] or 'NONE'}] (alias={llm['alias'] or 'NONE'}) ({f_llama})")
    print(f" [1]     model = {llm['model'] or '-'}")
    print(f" [2]    mmproj = {llm['mmproj'] or '(Disabled)'}")
    print(f" [3] draft-mtp = {llm['draft-mtp'] or '(Disabled / Native MTP)'}")
    print(f" [4] {lora_key:>9s} = {lora_val}")
    print(f"{p_lt_main}model_name: {wild_name}")
    print(f"{' ' * len(p_lt_main)}api_base: {lt_wild.get('base') or '-'}")
    print("-" * 90)
    print(f" [5] Reranker: [{rr['name'] or 'NONE'}] (alias={rr['alias'] or 'NONE'}) ({f_rerank})")
    print(f"     model = {rr['model'] or '-'}")
    print(f"     ({f_openwebui}): RAG_RERANKING_MODEL: {ow['rerank'] or 'NONE'}")
    print(f"       RAG_EXTERNAL_RERANKER_URL: {ow['rerank_url'] or '-'}")
    print("-" * 90)
    print(f" [6] TTS Audio: [{ca['tts_eng'] or 'NONE'}] (TTS_MODEL_ID={ca['tts_id'] or 'NONE'}) ({f_crispasr})")
    print(f"                {tts_full}")
    print(f"{p_lt_sub}model_name: {lt_tts.get('name') or 'NONE'}")
    print(f"{' ' * len(p_lt_sub)}api_base: {lt_tts.get('base') or '-'}")
    print(f"     ({f_openwebui}): AUDIO_TTS_MODEL: {ow['tts'] or 'NONE'}")
    print(f"       AUDIO_TTS_OPENAI_API_BASE_URL: {ow['tts_url'] or '-'}")
    print("-" * 90)
    print(f" [7] STT Audio: [{ca['stt_eng'] or 'NONE'}] (STT_MODEL_ID={ca['stt_id'] or 'NONE'}) ({f_crispasr})")
    print(f"                {stt_full}")
    print(f"{p_lt_sub}model_name: {lt_stt.get('name') or 'NONE'}")
    print(f"{' ' * len(p_lt_sub)}api_base: {lt_stt.get('base') or '-'}")
    print(f"     ({f_openwebui}): AUDIO_STT_MODEL: {ow['stt'] or 'NONE'}")
    print(f"       AUDIO_STT_OPENAI_API_BASE_URL: {ow['stt_url'] or '-'}")

    s_lt_llm = "OK" if (lt_wild.get("model") == "openai/*" and "llamacpp-rocm-svc" in lt_wild.get("base", "")) else "MISMATCH"
    s_tts = "OK" if (ca["tts_id"] and lt_tts.get("name") == ca["tts_id"] and lt_tts.get("model") == f"openai/{ca['tts_id']}") else "MISMATCH"
    s_stt = "OK" if (ca["stt_id"] and lt_stt.get("name") == ca["stt_id"] and lt_stt.get("model") == f"openai/{ca['stt_id']}") else "MISMATCH"
    s_ow_rr = "OK" if (ow["rerank"] and ow["rerank"] in (rr["name"], rr["alias"], os.path.basename(rr["model"]))) else "MISMATCH"
    s_ow_aud = "OK" if (ca["tts_id"] and ca["stt_id"] and ow["tts"] == ca["tts_id"] and ow["stt"] == ca["stt_id"]) else "MISMATCH"

    print("-" * 90)
    print(" Config Sync & Runtime Status:")
    print(f"   LLaMAcpp  : Main Pod: {pod_status('llamacpp-rocm', 'llamacpp-rocm')} | Rerank Pod: {pod_status('llamacpp-rocm', 'reranker')}")
    print(f"   LiteLLM   : Config[Main*:{s_lt_llm}, TTS:{s_tts}, STT:{s_stt}] | Pod: {pod_status('litellm', 'litellm-deploy')}")
    print(f"   OpenWebUI : Config[Rerank:{s_ow_rr}, Audio:{s_ow_aud}] | Pod: {pod_status('open-webui', 'open-webui-deploy')}")
    print(f"   CrispASR  : Config[TTS:{s_tts}, STT:{s_stt}] | Pod: {pod_status('crispasr', 'crispasr-deploy')}")
    print("=" * 90)
    print()

def update_ini_section(path, sec_name, kv_list, managed_keys=None):
    raw = read_f(path)
    m = re.search(r"^\s{4}\[(?!\*)[^\]]+\]\s*\n((?:\s{4}.*\n?)*)", raw, re.M)
    extra = []
    if m and managed_keys is not None:
        for ln in m.group(1).splitlines():
            km = re.match(r"^\s*([^=\s]+)\s*=", ln)
            if km and km.group(1) not in managed_keys:
                extra.append(ln.strip())
    lines = (
        [f"    [{sec_name}]"]
        + [f"    {k} = {v}" for k, v in kv_list if v]
        + [f"    {e}" for e in extra]
    )
    block = "\n".join(lines) + "\n"
    if m:
        new_raw = raw[:m.start()] + block + raw[m.end():]
    else:
        new_raw = raw.rstrip() + "\n\n" + block
    write_f(path, new_raw)

def update_litellm_audio(mode, model_id):
    raw = read_f(CFG["litellm"])
    if not raw: return
    pat = (
        r"(-\s*model_name:\s*)[^\n]+"
        r"(\n[ \t]+litellm_params:\n[ \t]+model:\s*)[^\n]+"
        rf"((?:\n[ \t]+(?!-\s*model_name:)[^\n]+)*?\n[ \t]+model_info:\n[ \t]+mode:\s*[\"']?{mode}[\"']?)"
    )
    raw = re.sub(pat, rf"\g<1>{model_id}\g<2>openai/{model_id}\g<3>", raw, count=1)
    write_f(CFG["litellm"], raw)

def update_openwebui_kv(updates):
    raw = read_f(CFG["openwebui"])
    if not raw: return
    for k, v in updates.items():
        raw = re.sub(rf'^(\s*{k}:\s*).*$', f'\\1"{v}"', raw, flags=re.M)
    write_f(CFG["openwebui"], raw)

def update_crispasr_env(updates):
    raw = read_f(CFG["crispasr"])
    if not raw: return
    for k, v in updates.items():
        raw = re.sub(rf'({k}\s*=\s*os\.getenv\("{k}",\s*")[^"]+("\))', rf"\g<1>{v}\g<2>", raw)
    write_f(CFG["crispasr"], raw)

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

    # Exclude mmproj, mtp, rerank, voice, asr files from main model selection
    main_list = [g for g in ggufs if not any(k in g[1].lower() for k in ("mmproj", "mtp", "rerank", "voice", "asr"))]
    # Show only mmproj files
    mmproj_list = [g for g in ggufs if "mmproj" in g[1].lower()]
    # Show only mtp files
    mtp_list = [g for g in ggufs if "mtp" in g[1].lower()]
    # Exclude mmproj, mtp, rerank, voice, asr files for LoRA selection
    lora_list = [g for g in ggufs if not any(k in g[1].lower() for k in ("mmproj", "mtp", "rerank", "voice", "asr"))]

    new_m = pick_item("1. Main Reasoning Model (.gguf)", main_list)
    new_mm = pick_item("2. Vision Projector (mmproj, Optional)", mmproj_list, allow_none=True)
    new_dr = pick_item("3. MTP Draft Model (mtp, Optional)", mtp_list, allow_none=True)
    new_lora = pick_item("4. LoRA Adapter (Optional)", lora_list, allow_none=True)

    m_path = cur["model"] if new_m is None else new_m
    mm_path = cur["mmproj"] if new_mm is None else new_mm
    dr_path = cur["draft-mtp"] if new_dr is None else new_dr
    lora_path = cur["lora"] if new_lora is None else new_lora
    lora_scale = cur["lora_scale"] if new_lora is None else ""

    if lora_path:
        if new_lora is None and cur["lora"]:
            cur_sc_txt = f"scaled:{cur['lora_scale']}" if cur["lora_scale"] else "default 1.0 (lora)"
            s_in = input(f"LoRA scale (Blank = keep '{cur_sc_txt}', 'default' = 1.0 lora, or enter number -> lora-scaled): ").strip()
            if s_in.lower() == "default":
                lora_scale = ""
            elif s_in != "":
                try:
                    float(s_in)
                    lora_scale = s_in
                except ValueError:
                    print("[WARN] Invalid scale number, keeping current.")
        else:
            s_in = input("LoRA scale (Blank = default 1.0 -> lora, or enter number -> lora-scaled): ").strip()
            if s_in != "":
                try:
                    float(s_in)
                    lora_scale = s_in
                except ValueError:
                    print("[WARN] Invalid scale number, using default 1.0 (lora).")
                    lora_scale = ""
    else:
        lora_scale = ""

    sugg_name = suggest_name(m_path) if new_m else (cur["name"] or suggest_name(m_path))

    print("\n--- Suggested Config [1]-[4] ---")
    print(f"  Display Name : [{sugg_name}]")
    print(f"  model        : {m_path}")
    print(f"  mmproj       : {mm_path or '(None)'}")
    print(f"  draft-mtp    : {dr_path or '(None)'}")
    if lora_path:
        if lora_scale:
            print(f"  lora-scaled  : {lora_path}:{lora_scale}")
        else:
            print(f"  lora         : {lora_path}")
    else:
        print(f"  lora         : (None)")
    print(f"  alias        : default")
    while True:
        final_name = input(f"Custom Display Model ID (No whitespace) (Blank = keep '{sugg_name}'): ").strip() or sugg_name
        if not re.search(r"\s", final_name):
            break
        print("[WARN] Model ID cannot contain whitespace. Please try again.")

    llama_cfg_name = os.path.basename(CFG["llama"])
    if input(f"Write changes to {llama_cfg_name}? [y/N]: ").strip().lower() != "y":
        print("[CANCELLED] No files modified.")
        return

    kv = [("model", m_path)]
    if mm_path: kv += [("mmproj", mm_path), ("mmproj-offload", "true")]
    if dr_path: kv += [("model-draft", dr_path)]
    if lora_path:
        if lora_scale:
            kv += [("lora-scaled", f"{lora_path}:{lora_scale}")]
        else:
            kv += [("lora", lora_path)]
    if not dr_path:
        kv += [("spec-type", "draft-mtp")]
    kv += [("spec-draft-n-max", "3"), ("alias", "default"), ("load-on-startup", "true")]
    managed = {
        "model", "mmproj", "mmproj-offload", "model-draft", "draft-mtp",
        "lora", "lora-scaled", "spec-type", "spec-draft-n-max", "alias", "load-on-startup",
    }
    update_ini_section(CFG["llama"], final_name, kv, managed_keys=managed)
    print("[OK] Config updated.")
    apply_cluster([("llama", "llamacpp-rocm", "llamacpp-rocm-deploy")])

def config_reranker():
    cur = parse_ini_model(CFG["rerank"])
    ggufs = scan_models(exts=(".gguf",))

    # Show only rerank files
    rerank_list = [g for g in ggufs if "rerank" in g[1].lower()]
    new_m = pick_item("5. Reranker Model (.gguf)", rerank_list)

    m_path = cur["model"] if new_m is None else new_m
    sugg_name = suggest_name(m_path) if new_m else (cur["name"] or suggest_name(m_path))

    print("\n--- Suggested Config [5] ---")
    print(f"  Display Name        : [{sugg_name}]")
    print(f"  model               : {m_path}")
    print(f"  alias               : reranker")
    print(f"  Open-WebUI Reranker : reranker")
    while True:
        final_name = input(f"Custom Display Model ID (No whitespace) (Blank = keep '{sugg_name}'): ").strip() or sugg_name
        if not re.search(r"\s", final_name):
            break
        print("[WARN] Model ID cannot contain whitespace. Please try again.")

    if input("Write changes to Reranker & Open-WebUI configs? [y/N]: ").strip().lower() != "y":
        print("[CANCELLED] No files modified.")
        return

    update_ini_section(CFG["rerank"], final_name, [("model", m_path), ("alias", "reranker"), ("load-on-startup", "true")], managed_keys={"model", "alias", "load-on-startup"})
    update_openwebui_kv({"RAG_RERANKING_MODEL": "reranker"})
    print("[OK] Configs updated.")
    apply_cluster([("rerank", "llamacpp-rocm", "llamacpp-reranker-deploy"), ("openwebui", "open-webui", "open-webui-deploy")])

def config_tts():
    ca = parse_crispasr()
    audio_files = scan_models(exts=(".gguf", ".onnx"))

    # Exclude mmproj, mtp, rerank from TTS selection
    tts_list = [f for f in audio_files if not any(k in f[1].lower() for k in ("mmproj", "mtp", "rerank"))]
    new_f = pick_item("6. TTS Model File (.gguf, .onnx)", tts_list)

    tts_dir = os.path.dirname(new_f) if new_f else ca["tts_dir"]
    tts_file = os.path.basename(new_f) if new_f else ca["tts_file"]
    tts_id = os.path.relpath(new_f, MODELS_DIR).split(os.sep)[0].replace("__", "/") if new_f else ca["tts_id"]
    default_eng = tts_id if new_f else (ca["tts_eng"] or tts_id)

    print("\n--- Suggested Config [6] TTS ---")
    print(f"  TTS_ENGINE_NAME : {default_eng}")
    print(f"  TTS_MODEL_ID    : {tts_id}")
    print(f"  TTS_MODEL_DIR   : {tts_dir}")
    print(f"  TTS_MODEL_FILE  : {tts_file}")
    final_eng = input(f"Custom TTS_ENGINE_NAME (Blank = keep '{default_eng}'): ").strip() or default_eng

    ca_cfg_name = os.path.basename(CFG["crispasr"]) or "CrispASR config"
    if input(f"Write changes to {ca_cfg_name}, LiteLLM & Open-WebUI configs? [y/N]: ").strip().lower() != "y":
        print("[CANCELLED] No files modified.")
        return

    update_crispasr_env({
        "TTS_ENGINE_NAME": final_eng,
        "TTS_MODEL_ID": tts_id,
        "TTS_MODEL_DIR": tts_dir,
        "TTS_MODEL_FILE": tts_file,
    })
    update_litellm_audio("audio_speech", tts_id)
    update_openwebui_kv({"AUDIO_TTS_MODEL": tts_id})
    print("[OK] TTS configs updated.")
    apply_cluster([("crispasr", "crispasr", "crispasr-deploy"), ("litellm", "litellm", "litellm-deploy"), ("openwebui", "open-webui", "open-webui-deploy")])

def config_stt():
    ca = parse_crispasr()
    audio_files = scan_models(exts=(".gguf", ".onnx"))

    # Exclude mmproj, mtp, rerank from STT selection
    stt_list = [f for f in audio_files if not any(k in f[1].lower() for k in ("mmproj", "mtp", "rerank"))]
    new_f = pick_item("7. STT Model File (.gguf, .onnx)", stt_list)

    stt_dir = os.path.dirname(new_f) if new_f else ca["stt_dir"]
    stt_file = os.path.basename(new_f) if new_f else ca["stt_file"]
    stt_id = os.path.relpath(new_f, MODELS_DIR).split(os.sep)[0].replace("__", "/") if new_f else ca["stt_id"]
    default_eng = stt_id if new_f else (ca["stt_eng"] or stt_id)

    print("\n--- Suggested Config [7] STT ---")
    print(f"  STT_ENGINE_NAME : {default_eng}")
    print(f"  STT_MODEL_ID    : {stt_id}")
    print(f"  STT_MODEL_DIR   : {stt_dir}")
    print(f"  STT_MODEL_FILE  : {stt_file}")
    final_eng = input(f"Custom STT_ENGINE_NAME (Blank = keep '{default_eng}'): ").strip() or default_eng

    ca_cfg_name = os.path.basename(CFG["crispasr"]) or "CrispASR config"
    if input(f"Write changes to {ca_cfg_name}, LiteLLM & Open-WebUI configs? [y/N]: ").strip().lower() != "y":
        print("[CANCELLED] No files modified.")
        return

    update_crispasr_env({
        "STT_ENGINE_NAME": final_eng,
        "STT_MODEL_ID": stt_id,
        "STT_MODEL_DIR": stt_dir,
        "STT_MODEL_FILE": stt_file,
    })
    update_litellm_audio("audio_transcription", stt_id)
    update_openwebui_kv({"AUDIO_STT_MODEL": stt_id})
    print("[OK] STT configs updated.")
    apply_cluster([("crispasr", "crispasr", "crispasr-deploy"), ("litellm", "litellm", "litellm-deploy"), ("openwebui", "open-webui", "open-webui-deploy")])

def test_all():
    print("\n" + "=" * 90)
    print(" [8] Cluster Services, Pods & API Health Check")
    print("=" * 90)
    for ns in ("llamacpp-rocm", "litellm", "open-webui", "crispasr"):
        print(f"\n>>> Namespace: {ns}")
        ok, out = run_cmd(["kubectl", "get", "svc,pods", "-n", ns])
        print(out if ok else f"  [ERR] {out}")
    print("\n>>> API Endpoint Probes (Direct ClusterIP):")
    probes = [
        ("LLaMAcpp Main", "llamacpp-rocm", "llamacpp-rocm-svc", "8080", "/health"),
        ("LLaMAcpp Rerank", "llamacpp-rocm", "llamacpp-reranker-svc", "8081", "/health"),
        ("LiteLLM Health", "litellm", "litellm-svc", "4000", "/health/liveliness"),
        ("Open-WebUI", "open-webui", "open-webui-svc", "8080", "/health"),
        ("CrispASR Health", "crispasr", "crispasr-svc", "8000", "/health"),
    ]
    for label, ns, svc, port, path in probes:
        ok_ip, ip = run_cmd(["kubectl", "get", "svc", "-n", ns, svc, "-o", "jsonpath={.spec.clusterIP}"], timeout=10)
        if not ok_ip or not ip:
            print(f"  - {label:16s}: [FAIL] Service {ns}/{svc} not found")
            continue
        ok, out = run_cmd(["curl", "-fsS", "-m", "5", f"http://{ip}:{port}{path}"], timeout=10)
        print(f"  - {label:16s}: [{'OK' if ok else 'FAIL'}] {out[:100]}")
    input("\nPress Enter to return...")

try:
    while True:
        show_dashboard()
        print(" Options: [1]-[4] Main/Vision/MTP/LoRA, [5] Reranker, [6] TTS, [7] STT, [8] Test All (Blank to Quit)")
        ch = input(" Select: ").strip()
        if ch == "": break
        elif ch in ("1", "2", "3", "4"): config_main()
        elif ch == "5": config_reranker()
        elif ch == "6": config_tts()
        elif ch == "7": config_stt()
        elif ch == "8": test_all()
        else: print("[WARN] Invalid option.")
except (EOFError, KeyboardInterrupt):
    print()

PYEOF
python3 "$PY_SCRIPT"