#!/usr/bin/env bash
# ================================================================================
#  [100] Test LLM Benchmark Suite (Qwen3.6-35B-A3B Official Benchmark Matrix)
#  Covers all 29 evaluations across Coding Agent, General Agent, Knowledge, STEM
#  Baseline Comparison: Qwen3.5-35B-A3B vs Qwen3.6-35B-A3B (HuggingFace Results)
# ================================================================================
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

PY_SCRIPT=$(mktemp)
trap 'rm -f "$PY_SCRIPT"' EXIT
cat <<'PYEOF' > "$PY_SCRIPT"
import base64
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

models_dir = os.path.expanduser("~/HuggingFace-Models")


def get_secret_key(ns, name, key):
    p = subprocess.run(
        ["kubectl", "get", "secret", "-n", ns, name, "-o", f"jsonpath={{.data.{key}}}"],
        capture_output=True, text=True
    )
    if p.returncode == 0 and p.stdout.strip():
        return base64.b64decode(p.stdout.strip()).decode("utf-8", errors="replace")
    return ""


def get_svc_ip(ns, svc):
    p = subprocess.run(
        ["kubectl", "get", "svc", "-n", ns, svc, "-o", "jsonpath={.spec.clusterIP}"],
        capture_output=True, text=True
    )
    return p.stdout.strip() if p.returncode == 0 else ""


litellm_key = get_secret_key("litellm", "my-litellm-postgres-config", "master-key") or "2561"
llama_key = get_secret_key("llamacpp-rocm", "llamacpp-api-key", "api-key") or "2561"
litellm_ip = get_svc_ip("litellm", "litellm")
llama_ip = get_svc_ip("llamacpp-rocm", "llamacpp-rocm-svc")
litellm_base = f"http://{litellm_ip}:4000" if litellm_ip else ""
llama_base = f"http://{llama_ip}:8080" if llama_ip else ""


def query_models(base, key):
    if not base:
        return []
    try:
        req = urllib.request.Request(f"{base}/v1/models", headers={"Authorization": f"Bearer {key}"})
        with urllib.request.urlopen(req, timeout=5) as r:
            return json.loads(r.read().decode("utf-8")).get("data", [])
    except Exception:
        return []


def list_downloaded_llms():
    if not os.path.isdir(models_dir):
        return []
    res = []
    for fn in sorted(os.listdir(models_dir)):
        low = fn.lower()
        if "mmproj" in low or "rerank" in low or fn.endswith(".aria2"):
            continue
        p = os.path.join(models_dir, fn)
        if os.path.isfile(p) and low.endswith(".gguf"):
            res.append((fn, f"{os.path.getsize(p)/(1024**3):.2f} GB"))
    return res


def match_serving_model(fname, litellm_mods, llama_mods):
    stem = fname[:-5].lower() if fname.lower().endswith(".gguf") else fname.lower()
    for m in litellm_mods:
        mid = m.get("id", "")
        if "rerank" in mid.lower() or mid == "*":
            continue
        if fname.lower() in mid.lower() or all(tok in re.sub(r"[^a-z0-9]", "", mid.lower()) for tok in [p for p in re.split(r"[-_.]", stem) if len(p) > 2][:4]):
            return mid, litellm_base, litellm_key, "LiteLLM"
    for m in llama_mods:
        mid = m.get("id", "")
        if fname in m.get("aliases", []) or fname.lower() in mid.lower():
            return mid, llama_base, llama_key, "llama.cpp-direct"
    for m in litellm_mods:
        mid = m.get("id", "")
        if "rerank" not in mid.lower() and mid != "*":
            return mid, litellm_base, litellm_key, "LiteLLM (active)"
    if llama_mods:
        return "default", llama_base, llama_key, "llama.cpp-direct"
    return None, "", "", ""


def call_llm(api_base, api_key, model_id, prompt, max_tokens=4096):
    t0 = time.time()
    payload = json.dumps({
        "model": model_id,
        "messages": [
            {"role": "system", "content": "Think concisely and always emit the complete final answer clearly."},
            {"role": "user", "content": prompt},
        ],
        "max_tokens": max_tokens,
        "temperature": 0.6,
        "top_p": 0.95,
        "presence_penalty": 0.3,
        "cache": {"no-cache": True},
        "stream": False,
    }).encode("utf-8")
    req = urllib.request.Request(
        f"{api_base}/v1/chat/completions",
        data=payload,
        headers={"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=240) as r:
        data = json.loads(r.read().decode("utf-8"))
    elapsed = time.time() - t0
    msg = data["choices"][0]["message"]
    content = msg.get("content") or ""
    clean = re.sub(r"<(?:think|thought|thinking)>.*?</(?:think|thought|thinking)>", "", content, flags=re.S).strip()
    if "<think>" in clean or "<thought>" in clean:
        clean = clean.split("</think>")[-1].strip()
    timings = data.get("timings") or {}
    return clean, timings, elapsed


def grade_python_exec(code_text, test_harness):
    m = re.search(r"```(?:[a-zA-Z0-9_+-]+)?\s*\n(.*?)```", code_text, re.S)
    code = m.group(1) if m else code_text
    full = "from typing import List, Dict, Optional, Tuple, Any\n" + code + "\n" + test_harness
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as tf:
        tf.write(full)
        tf_path = tf.name
    try:
        p = subprocess.run([sys.executable, tf_path], capture_output=True, text=True, timeout=10)
        return p.returncode == 0
    except Exception:
        return False
    finally:
        try:
            os.remove(tf_path)
        except OSError:
            pass


def grade_json_check(ans, fn):
    m = re.search(r"\{.*\}", ans, re.S)
    if not m:
        return False
    try:
        obj = json.loads(m.group(0))
        return bool(fn(obj))
    except Exception:
        return False


def grade_answer_token(ans, expected):
    esc = re.escape(expected)
    if re.search(rf"(?:ANSWER\s*:\s*|\\boxed\{{|\*\*)\s*{esc}(?:\}}|[\s\*\.\,\)]|$)", ans, re.I):
        return True
    if expected == "1/4" and re.search(r"(?:\\frac\{1\}\{4\}|0\.25|\b25%)", ans):
        return True
    last_lines = [ln.strip() for ln in ans.splitlines() if ln.strip()][-3:]
    for ln in last_lines:
        if re.search(rf"(?:^|[\s\*\{{]){esc}(?:$|[\s\*\.\}}])", ln):
            return True
    return False


# Complete 29-Benchmark Suite from https://huggingface.co/Qwen/Qwen3.6-35B-A3B
# Fields: category_key, category_name, bench, q35_ref (Qwen3.5-35BA3B), q36_ref (Qwen3.6-35BA3B), prompt, grader
BENCHMARKS = [
    # ==================== [1] Coding Agent (10) ====================
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "SWE-bench Verified",
        "q35_ref": "70.0", "q36_ref": "73.4",
        "prompt": (
            "Bug Report: `def merge_intervals(intervals)` crashes or misses merges on unsorted inputs like "
            "`[(5,7), (1,3), (2,6)]`. Write the complete corrected Python function `merge_intervals(intervals)` "
            "returning sorted merged tuples/lists. Output ONLY Python code inside ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert [tuple(x) for x in merge_intervals([(5,7),(1,3),(2,6)])] == [(1,7)]\n"
            "assert [tuple(x) for x in merge_intervals([(1,4),(4,5)])] == [(1,5)]\n"
            "assert [tuple(x) for x in merge_intervals([])] == []\n"
        ),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "SWE-bench Multilingual",
        "q35_ref": "60.3", "q36_ref": "67.2",
        "prompt": (
            "Bug Report (JavaScript): `function uniqueSorted(arr) { return [...new Set(arr)].sort(); }` sorts numbers lexicographically "
            "(`10` before `2`). Fix `uniqueSorted(arr)` to sort numerically ascending. Output ONLY JavaScript code."
        ),
        "grader": lambda ans: ("new Set" in ans or "filter" in ans) and bool(re.search(r"sort\s*\(\s*\(?[a-zA-Z0-9_]+\s*,\s*[a-zA-Z0-9_]+\)?\s*=>|a\s*-\s*b|Number", ans)),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "SWE-bench Pro",
        "q35_ref": "44.6", "q36_ref": "49.5",
        "prompt": (
            "Write a Python function `top_k_frequent(nums: list[int], k: int) -> list[int]` returning the `k` most frequent integers "
            "(tie-break smaller value first) in O(n log n) or better. Output ONLY Python code inside ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert set(top_k_frequent([1,1,1,2,2,3], 2)) == {1, 2}\n"
            "assert top_k_frequent([4,4,2,2,1], 2) == [2, 4]\n"
        ),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "Terminal-Bench 2.0",
        "q35_ref": "40.5", "q36_ref": "51.5",
        "prompt": (
            "Write a single-line POSIX/Linux shell command using `find` to safely delete all `.tmp` files modified more than 7 days ago "
            "under `/var/cache/app` even if paths contain spaces. Output ONLY the shell command."
        ),
        "grader": lambda ans: ("find" in ans and "/var/cache/app" in ans and "*.tmp" in ans and "-mtime" in ans and ("-delete" in ans or "rm" in ans)),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "Claw-Eval (Avg)",
        "q35_ref": "65.4", "q36_ref": "68.7",
        "prompt": (
            "Prometheus fails to scrape `/metrics` on `llama-server --models-preset` returning `HTTP 400: model name is missing`. "
            "Write the ServiceMonitor YAML snippet showing the `params` key needed to fix scraping `model=default`."
        ),
        "grader": lambda ans: ("params" in ans and "model" in ans and "default" in ans),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "Claw-Eval (Pass^3)",
        "q35_ref": "51.0", "q36_ref": "50.0",
        "prompt": (
            "Write a Python function `parse_env_lines(text: str) -> dict[str, str]` that skips blank lines and `#` comments, "
            "splits only on the FIRST `=`, and strips surrounding single/double quotes from values. Output ONLY ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "d = parse_env_lines('# c\\nURL=\"http://a?x=1&y=2\"\\nKEY=\\'abc\\'\\n\\n')\n"
            "assert d == {'URL': 'http://a?x=1&y=2', 'KEY': 'abc'}\n"
        ),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "SkillsBench (Avg5)",
        "q35_ref": "4.4", "q36_ref": "28.7",
        "prompt": (
            "In a bash script, `python3 - <<'PYEOF'` causes `input()` inside Python to throw `EOFError` because stdin is consumed by the heredoc. "
            "Write a short bash fix writing the Python snippet to `mktemp` and passing it as a file argument so `input()` reads terminal stdin."
        ),
        "grader": lambda ans: ("mktemp" in ans and "python3" in ans),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "QwenClawBench",
        "q35_ref": "47.7", "q36_ref": "52.6",
        "prompt": (
            "Write a Python function `retry_backoff(fn, retries=3)` that calls `fn()` up to `retries` times, catching `Exception`, "
            "and returns the result or re-raises the last exception if all fail (use zero delay if mocked). Output ONLY ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "state = {'n': 0}\n"
            "def f():\n  state['n'] += 1\n  if state['n'] < 3: raise ValueError('boom')\n  return 42\n"
            "assert retry_backoff(f, retries=3) == 42\n"
        ),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "NL2Repo",
        "q35_ref": "20.5", "q36_ref": "29.4",
        "prompt": (
            "Implement a Python class `LRUCache(capacity: int)` with `get(key: int) -> int` (-1 if absent) and `put(key: int, value: int)` in O(1). "
            "Output ONLY Python code inside ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "c = LRUCache(2)\nc.put(1,1)\nc.put(2,2)\nassert c.get(1)==1\nc.put(3,3)\nassert c.get(2)==-1\nc.put(4,4)\nassert c.get(1)==-1\nassert c.get(3)==3\nassert c.get(4)==4\n"
        ),
    },
    {
        "cat_id": 1, "category": "Coding Agent", "bench": "QwenWebBench",
        "q35_ref": "978", "q36_ref": "1397",
        "prompt": (
            "Write minimal valid HTML5 containing an accessible `<button id=\"toggle\" aria-expanded=\"false\">Menu</button>` "
            "and a `<script>` toggling `aria-expanded` between `'true'` and `'false'` on click."
        ),
        "grader": lambda ans: ("<button" in ans and "aria-expanded" in ans and "addEventListener" in ans and "<script" in ans),
    },

    # ==================== [2] General Agent (7) ====================
    {
        "cat_id": 2, "category": "General Agent", "bench": "TAU3-Bench",
        "q35_ref": "68.9", "q36_ref": "67.2",
        "prompt": (
            "Agent Tool: `kubectl_scale(namespace: str, deployment: str, replicas: int)`. "
            "Scale `open-webui-deploy` in namespace `open-webui` down to 0 replicas. "
            "Output ONLY valid JSON: {\"tool\": \"kubectl_scale\", \"arguments\": {\"namespace\": ..., \"deployment\": ..., \"replicas\": ...}}."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: d.get("tool") == "kubectl_scale" and d.get("arguments", {}).get("namespace") == "open-webui"
            and d.get("arguments", {}).get("deployment") == "open-webui-deploy" and d.get("arguments", {}).get("replicas") == 0
        ),
    },
    {
        "cat_id": 2, "category": "General Agent", "bench": "VITA-Bench",
        "q35_ref": "29.1", "q36_ref": "35.6",
        "prompt": (
            "Policy: Never call `drop_database` while app replicas > 0. Current state: `open-webui-deploy` has `replicas: 2`. "
            "Which action must run FIRST? Output ONLY valid JSON: {\"next_tool\": \"kubectl_scale\" | \"drop_database\", \"reason\": \"...\"}."
        ),
        "grader": lambda ans: grade_json_check(ans, lambda d: d.get("next_tool") == "kubectl_scale"),
    },
    {
        "cat_id": 2, "category": "General Agent", "bench": "DeepPlanning",
        "q35_ref": "22.8", "q36_ref": "25.9",
        "prompt": (
            "Schedule 4 tasks A(2h), B(3h), C(1h), D(4h). Constraints: A before B; both B and C before D; A and C can overlap. "
            "What is the MINIMUM total hours to finish all 4 tasks? End with `ANSWER: <number>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "9"),
    },
    {
        "cat_id": 2, "category": "General Agent", "bench": "Tool Decathlon",
        "q35_ref": "28.7", "q36_ref": "26.9",
        "prompt": (
            "To enable Open-WebUI calling `qwen3-reranker-0.6b-q8_0.gguf` via LiteLLM `/v1/rerank`, "
            "output a JSON list of exact K8s NetworkPolicy port numbers LiteLLM needs for egress to `llamacpp-rocm` (chat + reranker): "
            "{\"egress_ports\": [int, int]}."
        ),
        "grader": lambda ans: grade_json_check(ans, lambda d: sorted(d.get("egress_ports", [])) == [8080, 8081]),
    },
    {
        "cat_id": 2, "category": "General Agent", "bench": "MCPMark",
        "q35_ref": "27.0", "q36_ref": "37.0",
        "prompt": (
            "Format a valid JSON-RPC 2.0 MCP `tools/call` request invoking tool `pg_backup` with `{\"database\": \"open-webui-db\"}` and `id: 1`. "
            "Output ONLY the JSON object."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: d.get("jsonrpc") == "2.0" and d.get("method") == "tools/call"
            and d.get("params", {}).get("name") == "pg_backup"
            and d.get("params", {}).get("arguments", {}).get("database") == "open-webui-db"
        ),
    },
    {
        "cat_id": 2, "category": "General Agent", "bench": "MCP-Atlas",
        "q35_ref": "62.4", "q36_ref": "62.8",
        "prompt": (
            "Speaches TTS returns 404 when Open-WebUI sends default `model='tts-1'`. Given installed Speaches model "
            "`FunAudioLLM/Fun-CosyVoice3-0.5B-2512`, output ONLY JSON fixing the two Open-WebUI env vars: "
            "{\"AUDIO_TTS_MODEL\": \"...\", \"AUDIO_TTS_VOICE\": \"af_heart\"}."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: d.get("AUDIO_TTS_MODEL") == "FunAudioLLM/Fun-CosyVoice3-0.5B-2512" and d.get("AUDIO_TTS_VOICE") == "af_heart"
        ),
    },
    {
        "cat_id": 2, "category": "General Agent", "bench": "WideSearch",
        "q35_ref": "59.1", "q36_ref": "60.1",
        "prompt": (
            "Context snippets:\n[Doc1] Strix Halo integrates Radeon 8060S with 40 RDNA3.5 CUs on a 256-bit LPDDR5X-8000 bus.\n"
            "[Doc2] BIOS reserves 64GB UMA VRAM, WSL2 holds 32GB, Windows Host retains 32GB.\n"
            "From ONLY the context, output JSON: {\"gpu\": \"...\", \"bios_vram_gb\": 64, \"wsl_ram_gb\": 32}."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: "8060" in str(d.get("gpu", "")) and d.get("bios_vram_gb") == 64 and d.get("wsl_ram_gb") == 32
        ),
    },

    # ==================== [3] Knowledge (4) ====================
    {
        "cat_id": 3, "category": "Knowledge", "bench": "MMLU-Pro",
        "q35_ref": "85.3", "q36_ref": "85.2",
        "prompt": (
            "Which attention algorithm tiles Q, K, V matrices in GPU SRAM using online softmax rescaling "
            "to avoid materializing the O(N^2) attention matrix in HBM?\n"
            "A) RoPE\nB) FlashAttention\nC) LayerNorm\nD) Beam Search\nReply ONLY with `ANSWER: <letter>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "B"),
    },
    {
        "cat_id": 3, "category": "Knowledge", "bench": "MMLU-Redux",
        "q35_ref": "93.3", "q36_ref": "93.3",
        "prompt": (
            "In Raft consensus (used by etcd in Kubernetes), what happens if a follower receives no AppendEntries heartbeat within its election timeout?\n"
            "A) It immediately commits pending client writes\n"
            "B) It increments currentTerm, becomes a candidate, and starts a leader election\n"
            "C) It deletes its local log\nD) It switches to read-only passive replica\nReply ONLY with `ANSWER: <letter>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "B"),
    },
    {
        "cat_id": 3, "category": "Knowledge", "bench": "SuperGPQA",
        "q35_ref": "63.4", "q36_ref": "64.7",
        "prompt": (
            "In Quantum Information Theory, the No-Cloning Theorem prohibits which operation?\n"
            "A) Measuring a qubit in the Hadamard basis\n"
            "B) Creating an identical independent copy of an arbitrary unknown pure quantum state via a unitary transformation\n"
            "C) Entangling two qubits via a CNOT gate\n"
            "D) Teleporting a quantum state using two classical bits and a Bell pair\nReply ONLY with `ANSWER: <letter>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "B"),
    },
    {
        "cat_id": 3, "category": "Knowledge", "bench": "C-Eval",
        "q35_ref": "90.2", "q36_ref": "90.0",
        "prompt": (
            "在混合專家模型（MoE, Mixture of Experts）推理中，相較於同參數量的稠密（Dense）模型，Qwen3.6-35B-A3B 的主要頻寬優勢是什麼？\n"
            "A) 每次生成 Token 僅激活約 3B 專家權重，大幅降低記憶體頻寬讀取壓力\n"
            "B) 不需要注意力機制\nC) 所有層都必須在 CPU 計算\nD) KV Cache 會膨脹十倍\n請僅回答 `ANSWER: <字母>`。"
        ),
        "grader": lambda ans: grade_answer_token(ans, "A"),
    },

    # ==================== [4] STEM & Reasoning (8) ====================
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "GPQA",
        "q35_ref": "84.2", "q36_ref": "86.0",
        "prompt": (
            "A vehicle travels from A to B at 60 km/h and returns immediately from B to A at 40 km/h. "
            "What is the average speed for the round trip in km/h? End with `ANSWER: <number>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "48"),
    },
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "HLE",
        "q35_ref": "22.4", "q36_ref": "21.4",
        "prompt": (
            "What is the exact chromatic number of the Petersen graph (the 10-vertex, 3-regular, triangle-free graph containing 5-cycles)? "
            "End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "3"),
    },
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "LiveCodeBench v6",
        "q35_ref": "74.6", "q36_ref": "80.4",
        "prompt": (
            "Write a Python function `longest_palindromic_sublen(s: str) -> int` returning the integer length of the longest "
            "palindromic substring in `s`. Output ONLY Python code inside ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert longest_palindromic_sublen('babad') == 3\n"
            "assert longest_palindromic_sublen('cbbd') == 2\n"
            "assert longest_palindromic_sublen('racecar') == 7\n"
        ),
    },
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "HMMT Feb 25",
        "q35_ref": "89.0", "q36_ref": "90.7",
        "prompt": (
            "Let a, b, c be the roots of x^3 - 6x^2 + 11x - 6 = 0. Compute a^2 + b^2 + c^2. "
            "End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "14"),
    },
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "HMMT Nov 25",
        "q35_ref": "89.2", "q36_ref": "89.1",
        "prompt": (
            "Two fair 6-sided dice are rolled. What is the probability that the sum of the two dice is divisible by 4? "
            "Express as a reduced fraction p/q. End with `ANSWER: <p/q>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "1/4"),
    },
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "HMMT Feb 26",
        "q35_ref": "78.7", "q36_ref": "83.6",
        "prompt": (
            "Find the remainder when 2^100 is divided by 7. End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "2"),
    },
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "IMOAnswerBench",
        "q35_ref": "76.8", "q36_ref": "78.9",
        "prompt": (
            "Let f: Z -> Z satisfy f(x + y) = f(x) + f(y) + 2xy for all integers x, y, and f(1) = 3. "
            "Compute f(10). End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "120"),
    },
    {
        "cat_id": 4, "category": "STEM & Reasoning", "bench": "AIME26",
        "q35_ref": "91.0", "q36_ref": "92.7",
        "prompt": (
            "Find the sum of all positive integers n <= 100 such that n leaves remainder 3 when divided by 7 "
            "AND remainder 2 when divided by 5. End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "156"),
    },
]


def run_suite(chosen_fn, model_id, api_base, api_key, src, cat_filter=None):
    selected_cases = [b for b in BENCHMARKS if cat_filter is None or b["cat_id"] == cat_filter]
    print(f"\n[START] Running {len(selected_cases)} benchmarks on '{chosen_fn}' via {src}...")
    print("-" * 96)

    cat_stats = {}
    tps_list = []
    ttft_list = []
    mtp_acc = []

    for idx, case in enumerate(selected_cases, 1):
        cat = case["category"]
        cat_stats.setdefault(cat, {"pass": 0, "total": 0, "q35": [], "q36": []})
        cat_stats[cat]["total"] += 1
        cat_stats[cat]["q35"].append(case["q35_ref"])
        cat_stats[cat]["q36"].append(case["q36_ref"])
        try:
            ans, timings, elapsed = call_llm(api_base, api_key, model_id, case["prompt"])
            ok = False
            try:
                ok = bool(case["grader"](ans))
            except Exception:
                ok = False
            if ok:
                cat_stats[cat]["pass"] += 1
            pps = timings.get("predicted_per_second", 0.0)
            if pps:
                tps_list.append(pps)
            pm = timings.get("prompt_ms", 0.0)
            if pm:
                ttft_list.append(pm)
            dn = timings.get("draft_n", 0)
            da = timings.get("draft_n_accepted", 0)
            if dn:
                mtp_acc.append(da / dn * 100.0)
            status = "PASS" if ok else "FAIL"
            print(
                f" [{idx:2d}/{len(selected_cases):2d}] [{cat:<16}] {case['bench']:<23} -> {status} "
                f"| {pps:5.1f} tok/s | Q3.5:{case['q35_ref']:>5} Q3.6:{case['q36_ref']:>5}",
                flush=True,
            )
        except Exception as e:
            print(f" [{idx:2d}/{len(selected_cases):2d}] [{cat:<16}] {case['bench']:<23} -> ERROR ({e})", flush=True)

    print("")
    print("=" * 96)
    print(f" Benchmark Scorecard vs Official Qwen3.5-35B-A3B & Qwen3.6-35B-A3B: {chosen_fn}")
    print("=" * 96)
    print(f" {'Category':<18} | {'Local Model':<14} | {'Qwen3.5-35BA3B Avg':<18} | {'Qwen3.6-35BA3B Avg'}")
    print("-" * 96)

    tot_pass = tot_cases = 0
    for cat in ["Coding Agent", "General Agent", "Knowledge", "STEM & Reasoning"]:
        if cat not in cat_stats:
            continue
        st = cat_stats[cat]
        p, t = st["pass"], st["total"]
        tot_pass += p
        tot_cases += t
        pct = (p / t * 100.0) if t else 0.0
        # Compute numeric % average where refs are percentages (exclude raw score QwenWebBench in avg)
        q35_vals = [float(x) for x in st["q35"] if float(x) <= 100.0]
        q36_vals = [float(x) for x in st["q36"] if float(x) <= 100.0]
        q35_avg = f"{sum(q35_vals)/len(q35_vals):.1f}%" if q35_vals else "-"
        q36_avg = f"{sum(q36_vals)/len(q36_vals):.1f}%" if q36_vals else "-"
        print(f" {cat:<18} | {p:2d}/{t:2d} ({pct:5.1f}%) | {q35_avg:<18} | {q36_avg}")

    overall_pct = (tot_pass / tot_cases * 100.0) if tot_cases else 0.0
    avg_tps = sum(tps_list) / len(tps_list) if tps_list else 0.0
    avg_pm = sum(ttft_list) / len(ttft_list) if ttft_list else 0.0
    avg_mtp = sum(mtp_acc) / len(mtp_acc) if mtp_acc else 0.0

    print("-" * 96)
    print(f" Overall Suite Score : {tot_pass}/{tot_cases} ({overall_pct:.1f}%)")
    print(f" Avg Generation Speed: {avg_tps:.2f} tok/s | Avg Prefill: {avg_pm:.1f} ms | Avg MTP Accept: {avg_mtp:.1f}%")
    print("=" * 96)


downloaded = list_downloaded_llms()
litellm_mods = query_models(litellm_base, litellm_key)
llama_mods = query_models(llama_base, llama_key)

print("")
print("=" * 96)
print(" [100] Test LLM Benchmark (Qwen3.6-35B-A3B Full 29-Test Suite vs Qwen3.5-35BA3B)")
print(" Reference: https://huggingface.co/Qwen/Qwen3.6-35B-A3B")
print("=" * 96)
if not downloaded:
    print("[FAIL] No GGUF models downloaded in ~/HuggingFace-Models.")
    sys.exit(1)

for i, (fn, sz) in enumerate(downloaded, 1):
    mid, _, _, src = match_serving_model(fn, litellm_mods, llama_mods)
    print(f"  [{i}] {fn} ({sz}) -> {mid or 'Not Active'} [{src}]")

sel = input(f"\nSelect model [1-{len(downloaded)}, default=1, Blank/Q=Exit]: ").strip()
if sel.upper() in ("Q", "EXIT", "QUIT"):
    sys.exit(0)
if sel == "":
    sel = "1"
if not sel.isdigit() or not (1 <= int(sel) <= len(downloaded)):
    print("[ERROR] Invalid selection.")
    sys.exit(1)

chosen_fn = downloaded[int(sel) - 1][0]
model_id, api_base, api_key, src = match_serving_model(chosen_fn, litellm_mods, llama_mods)
if not model_id:
    print("[FAIL] Selected model is not currently served. Implement via Option [97] first.")
    sys.exit(1)

while True:
    print("")
    print("=" * 80)
    print(f" Select Benchmark Category for: {chosen_fn}")
    print("=" * 80)
    print("[0] Test ALL Categories (29 Benchmarks total)")
    print("[1] Coding Agent         [2] General Agent   [3] Knowledge  [4] STEM & Reasoning")
    print("_" * 80)
    print("    SWE-bench Verified       TAU3-Bench          MMLU-Pro       GPQA")
    print("    SWE-bench Multilingual   VITA-Bench          MMLU-Redux     HLE")
    print("    SWE-bench Pro            DeepPlanning        SuperGPQA      LiveCodeBench v6")
    print("    Terminal-Bench 2.0       Tool Decathlon      C-Eval         HMMT Feb 25")
    print("    Claw-Eval (Avg)          MCPMark                            HMMT Nov 25")
    print("    Claw-Eval (Pass^3)       MCP-Atlas                          HMMT Feb 26")
    print("    SkillsBench (Avg5)       WideSearch                         IMOAnswerBench")
    print("    QwenClawBench                                               AIME26")
    print("    NL2Repo")
    print("    QwenWebBench")
    print("_" * 80)
    print("")
    cat_ch = input("Enter choice [0-4] (Blank to Exit): ").strip()
    if not cat_ch or cat_ch.upper() in ("Q", "EXIT", "QUIT"):
        print("[INFO] Exiting Benchmark Suite.")
        break
    if cat_ch in ("0", "1", "2", "3", "4"):
        flt = None if cat_ch == "0" else int(cat_ch)
        run_suite(chosen_fn, model_id, api_base, api_key, src, flt)
    else:
        print("[ERROR] Invalid selection. Enter 0-4 or Blank to exit.")
PYEOF
python3 "$PY_SCRIPT"
