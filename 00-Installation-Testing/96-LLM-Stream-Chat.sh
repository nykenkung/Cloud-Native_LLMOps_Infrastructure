#!/usr/bin/env bash
# ================================================================================
#  [96] Interactive LLM CLI Chat (Real-Time Reasoning & Answer Streaming)
#  List live models from LLaMAcpp Direct & LiteLLM Gateway and stream responses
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
import time
import urllib.error
import urllib.request

try:
    import readline
except ImportError:
    pass

def get_secret_key(ns, name, key):
    p = subprocess.run(
        ["kubectl", "get", "secret", "-n", ns, name, "-o", f"jsonpath={{.data['{key}']}}"],
        capture_output=True, text=True
    )
    if p.returncode == 0 and p.stdout.strip():
        return base64.b64decode(p.stdout.strip()).decode("utf-8", errors="replace").strip()
    return ""

def get_svc_info(ns, *svc_names):
    for svc in svc_names:
        p = subprocess.run(
            ["kubectl", "get", "svc", "-n", ns, svc, "-o", "json"],
            capture_output=True, text=True
        )
        if p.returncode == 0 and p.stdout.strip():
            try:
                data = json.loads(p.stdout)
                cluster_ip = data.get("spec", {}).get("clusterIP", "")
                if cluster_ip and cluster_ip != "None":
                    ports = data.get("spec", {}).get("ports", [])
                    port = ports[0].get("port") if ports else None
                    lb_ing = data.get("status", {}).get("loadBalancer", {}).get("ingress", [])
                    lb_hosts = [x.get("hostname") or x.get("ip") for x in lb_ing if x.get("hostname") or x.get("ip")]
                    return svc, cluster_ip, port, lb_hosts
            except json.JSONDecodeError:
                pass
    return "", "", None, []

def clean_base_url(url):
    u = url.strip().rstrip("/")
    if u.endswith("/v1"):
        u = u[:-3]
    return u

def is_lan_host(host):
    h = host.lower()
    return (
        h.endswith((".sslip.io", ".nip.io", ".local", ".lan"))
        or h.startswith(("192.168.", "10.", "172."))
    )

def get_external_urls(ns, fallback_urls=None):
    lan_urls = []
    ext_urls = []

    # 1. Check Ingress + nginx server-alias
    p = subprocess.run(
        ["kubectl", "get", "ingress", "-n", ns, "-o", "json"],
        capture_output=True, text=True
    )
    if p.returncode == 0 and p.stdout.strip():
        try:
            items = json.loads(p.stdout).get("items", [])
            for item in items:
                tls_hosts = set()
                for t in item.get("spec", {}).get("tls", []) or []:
                    for h in t.get("hosts", []) or []:
                        tls_hosts.add(h)
                for rule in item.get("spec", {}).get("rules", []) or []:
                    host = rule.get("host")
                    if host:
                        scheme = "https" if host in tls_hosts else "http"
                        url = f"{scheme}://{host}"
                        if is_lan_host(host):
                            lan_urls.append(url)
                        else:
                            ext_urls.append(url)
                aliases = item.get("metadata", {}).get("annotations", {}).get("nginx.ingress.kubernetes.io/server-alias", "")
                for alias in (a.strip() for a in aliases.split(",") if a.strip()):
                    url = f"http://{alias}"
                    if is_lan_host(alias):
                        lan_urls.append(url)
                    else:
                        ext_urls.append(url)
        except json.JSONDecodeError:
            pass

    # 2. Check Gateway API HTTPRoute (if CRD exists)
    p = subprocess.run(
        ["kubectl", "get", "httproute", "-n", ns, "-o", "json"],
        capture_output=True, text=True
    )
    if p.returncode == 0 and p.stdout.strip():
        try:
            items = json.loads(p.stdout).get("items", [])
            for item in items:
                for host in item.get("spec", {}).get("hostnames", []) or []:
                    url = f"https://{host}"
                    if is_lan_host(host):
                        lan_urls.append(url)
                    else:
                        ext_urls.append(url)
        except json.JSONDecodeError:
            pass

    if not lan_urls and not ext_urls and fallback_urls:
        ext_urls.extend(fallback_urls)

    seen = set()
    result = []
    for u in lan_urls:
        cu = clean_base_url(u)
        if cu and cu not in seen:
            seen.add(cu)
            result.append((cu, "Ingress - LAN Only"))
    for u in ext_urls:
        cu = clean_base_url(u)
        if cu and cu not in seen:
            seen.add(cu)
            result.append((cu, "External - Public Access"))
    return result

def build_endpoints():
    # 1. LLaMAcpp Direct (First)
    llama_key = get_secret_key("llamacpp-rocm", "my-llamacpp-secret", "api-key")
    llama_svc, llama_ip, llama_port, llama_lb = get_svc_info("llamacpp-rocm", "llamacpp-rocm-svc")
    llama_port = llama_port or 8080
    llama_base = f"http://{llama_ip}:{llama_port}" if llama_ip else ""
    llama_urls = []
    if llama_ip:
        llama_urls.append(f"http://{llama_svc}.llamacpp-rocm.svc:{llama_port} (ClusterDNS - K3s Cluster Pods Only)")
        llama_urls.append(f"http://{llama_ip}:{llama_port} (ClusterIP - Host Only)")
    for h in llama_lb:
        llama_urls.append(f"http://{h}:{llama_port} (LoadBalancer)")
    env_llama_ext = [u.strip() for u in os.environ.get("LLAMACPP_EXTERNAL_URL", "").split(",") if u.strip()]
    for u, label in get_external_urls("llamacpp-rocm", env_llama_ext):
        llama_urls.append(f"{u} ({label})")

    # 2. LiteLLM Gateway (Second)
    litellm_key = get_secret_key("litellm", "my-litellm-postgres-secret", "master-key")
    litellm_svc, litellm_ip, litellm_port, litellm_lb = get_svc_info("litellm", "litellm-svc", "litellm")
    litellm_port = litellm_port or 4000
    litellm_base = f"http://{litellm_ip}:{litellm_port}" if litellm_ip else ""
    litellm_urls = []
    if litellm_ip:
        litellm_urls.append(f"http://{litellm_svc}.litellm.svc:{litellm_port} (ClusterDNS - K3s Cluster Pods Only)")
        litellm_urls.append(f"http://{litellm_ip}:{litellm_port} (ClusterIP - Host Only)")
    for h in litellm_lb:
        litellm_urls.append(f"http://{h}:{litellm_port} (LoadBalancer)")
    env_litellm_ext = [u.strip() for u in os.environ.get("LITELLM_EXTERNAL_URL", "https://api.kung.nyc").split(",") if u.strip()]
    for u, label in get_external_urls("litellm", env_litellm_ext):
        litellm_urls.append(f"{u} ({label})")

    return [
        {
            "name": "LLaMAcpp Direct",
            "base": llama_base,
            "key": llama_key,
            "urls": llama_urls,
        },
        {
            "name": "LiteLLM Gateway",
            "base": litellm_base,
            "key": litellm_key,
            "urls": litellm_urls,
        },
    ]

def query_models(base, key):
    if not base:
        return []
    try:
        req = urllib.request.Request(
            f"{base}/v1/models",
            headers={"Authorization": f"Bearer {key}"}
        )
        with urllib.request.urlopen(req, timeout=5) as r:
            data = json.loads(r.read().decode("utf-8"))
            return data.get("data", [])
    except Exception:
        return []

def format_model_label(m):
    mid = m.get("id", "")
    aliases = m.get("aliases") or []
    is_default = (mid.lower() == "default") or any(a.lower() == "default" for a in aliases)
    label = mid
    if is_default and mid.lower() != "default":
        label = f"{mid} [Default]"
    elif mid.lower() == "default":
        label = "Default"
    elif mid == "*":
        label = "* (Wildcard -> LLaMAcpp)"
    return label

def select_model(endpoints):
    print("")
    print("=" * 80)
    print(" [96] Interactive LLM CLI Chat (Real-Time Streaming Mode)")
    print("=" * 80)

    choices = []
    idx = 1

    for ep in endpoints:
        mods = query_models(ep["base"], ep["key"])
        ep["models"] = mods
        print(f"\n[{ep['name']}] ({len(mods)} {'Models' if len(mods) > 1 else 'Model'})")
        if ep["urls"]:
            for u in ep["urls"]:
                print(f"  API : {u}")
        else:
            print("  API : [Not Found]")

        if not mods:
            print("  (No active models returned)")
            continue

        for m in mods:
            mid = m.get("id", "")
            label = format_model_label(m)
            print(f"  {idx:2d}) {label}")
            choices.append({
                "index": idx,
                "ep_name": ep["name"],
                "base": ep["base"],
                "key": ep["key"],
                "model_id": mid,
                "label": label,
            })
            idx += 1

    print("")
    if not choices:
        print("[FAIL] No active models found on LLaMAcpp Direct or LiteLLM Gateway.")
        sys.exit(1)

    while True:
        try:
            ch = input(f"Select a model [1-{len(choices)}, Default=1, Q=Quit]: ").strip()
        except (EOFError, KeyboardInterrupt):
            print("\n[INFO] Cancelled.")
            sys.exit(0)
        if ch.upper() == "Q":
            sys.exit(0)
        if ch == "":
            ch = "1"
        if ch.isdigit() and 1 <= int(ch) <= len(choices):
            sel = choices[int(ch) - 1]
            model_id = sel["model_id"]
            if model_id == "*":
                llama_mods = endpoints[0].get("models", [])
                fallback_id = llama_mods[0].get("id", "default") if llama_mods else "default"
                custom = input(f"Enter target model ID for LiteLLM '*' [Default={fallback_id}]: ").strip()
                model_id = custom or fallback_id
            print(f"\n[OK] Route : {sel['ep_name']} ({sel['base']})")
            print(f"     Model : {model_id}")
            return model_id, sel["base"], sel["key"], sel["ep_name"]
        print("[ERROR] Invalid choice.")

def print_commands(max_tokens, temperature, show_think):
    think_str = "ON" if show_think else "OFF"
    print("")
    print("-" * 86)
    print(f" [Commands] (MaxTokens: {max_tokens}, Temp: {temperature}, Think: {think_str})")
    print("   /model     Switch model / endpoint       /route         Toggle Direct/Gateway")
    print("   /clear     Clear chat history            /system <msg>  Set/clear system prompt")
    print("   /think     Toggle thinking process       /tokens <?>    Set max_tokens (e.g. 4096)")
    print("   /temp <?>  Set temperature (e.g. 0.7)    /info          Show route/model/params")
    print("   /save [f]  Save chat to filename         /help          Show this command list")
    print("   /exit      Exit chat (or Blank Enter)")
    print("-" * 86)

def stream_chat(api_base, api_key, model_id, messages, max_tokens, temperature, show_think=True):
    payload = json.dumps({
        "model": model_id,
        "messages": messages,
        "max_tokens": max_tokens,
        "temperature": temperature,
        "stream": True,
        "stream_options": {"include_usage": True},
    }).encode("utf-8")

    req = urllib.request.Request(
        f"{api_base}/v1/chat/completions",
        data=payload,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
        },
    )

    in_think = False
    think_printed = False
    answer_printed = False
    tag_buf = ""
    full_reply_parts = []
    timings_info = None
    usage_info = None
    interrupted = False

    t_start = time.perf_counter()
    t_first_tok = None

    try:
        with urllib.request.urlopen(req, timeout=300) as resp:
            try:
                for raw_line in resp:
                    line = raw_line.decode("utf-8", errors="replace").strip()
                    if not line or not line.startswith("data:"):
                        continue
                    data_str = line[5:].strip()
                    if data_str == "[DONE]":
                        break
                    try:
                        chunk = json.loads(data_str)
                    except json.JSONDecodeError:
                        continue

                    if chunk.get("timings"):
                        timings_info = chunk["timings"]
                    if chunk.get("usage"):
                        usage_info = chunk["usage"]

                    choices = chunk.get("choices") or []
                    if not choices:
                        continue
                    delta = choices[0].get("delta") or {}

                    # Case 1: Dedicated reasoning_content stream field
                    r_tok = delta.get("reasoning_content")
                    if r_tok:
                        if t_first_tok is None:
                            t_first_tok = time.perf_counter()
                        if show_think:
                            if not think_printed:
                                sys.stdout.write("\n\033[36m[Thinking Process]\033[0m\n")
                                think_printed = True
                            sys.stdout.write(f"\033[90m{r_tok}\033[0m")
                            sys.stdout.flush()

                    # Case 2: Standard content stream (may contain inline <think>...</think>)
                    c_tok = delta.get("content")
                    if not c_tok:
                        continue
                    if t_first_tok is None:
                        t_first_tok = time.perf_counter()

                    full_reply_parts.append(c_tok)
                    tag_buf += c_tok

                    while tag_buf:
                        if not in_think:
                            m_open = re.search(r"<(think|thought|thinking)>", tag_buf)
                            if m_open:
                                before = tag_buf[:m_open.start()]
                                if before:
                                    if not answer_printed:
                                        sys.stdout.write("\n\033[32m[Answer]\033[0m\n")
                                        answer_printed = True
                                    sys.stdout.write(before)
                                if show_think and not think_printed:
                                    sys.stdout.write("\n\033[36m[Thinking Process]\033[0m\n")
                                    think_printed = True
                                in_think = True
                                tag_buf = tag_buf[m_open.end():]
                            elif "<" in tag_buf and len(tag_buf) - tag_buf.rfind("<") < 12:
                                idx = tag_buf.rfind("<")
                                out = tag_buf[:idx]
                                if out:
                                    if not answer_printed:
                                        sys.stdout.write("\n\033[32m[Answer]\033[0m\n")
                                        answer_printed = True
                                    sys.stdout.write(out)
                                tag_buf = tag_buf[idx:]
                                break
                            else:
                                if not answer_printed and tag_buf.strip():
                                    sys.stdout.write("\n\033[32m[Answer]\033[0m\n")
                                    answer_printed = True
                                if answer_printed or tag_buf.strip():
                                    sys.stdout.write(tag_buf)
                                    tag_buf = ""
                                else:
                                    break
                        else:
                            m_close = re.search(r"</(think|thought|thinking)>", tag_buf)
                            if m_close:
                                inside = tag_buf[:m_close.start()]
                                if show_think and inside:
                                    sys.stdout.write(f"\033[90m{inside}\033[0m")
                                in_think = False
                                tag_buf = tag_buf[m_close.end():]
                            elif "<" in tag_buf and len(tag_buf) - tag_buf.rfind("<") < 13:
                                idx = tag_buf.rfind("<")
                                out = tag_buf[:idx]
                                if show_think and out:
                                    sys.stdout.write(f"\033[90m{out}\033[0m")
                                tag_buf = tag_buf[idx:]
                                break
                            else:
                                if show_think:
                                    sys.stdout.write(f"\033[90m{tag_buf}\033[0m")
                                tag_buf = ""
                    sys.stdout.flush()
            except KeyboardInterrupt:
                interrupted = True
                sys.stdout.write("\n\033[33m[Interrupted by user]\033[0m")

            if tag_buf and not interrupted:
                if in_think:
                    if show_think:
                        sys.stdout.write(f"\033[90m{tag_buf}\033[0m")
                else:
                    if not answer_printed and tag_buf.strip():
                        sys.stdout.write("\n\033[32m[Answer]\033[0m\n")
                    sys.stdout.write(tag_buf)
            sys.stdout.write("\n")

            t_end = time.perf_counter()
            ttft = (t_first_tok - t_start) if t_first_tok else 0.0
            gen_time = (t_end - t_first_tok) if t_first_tok else (t_end - t_start)

            if timings_info:
                pps = timings_info.get("predicted_per_second", 0.0)
                prps = timings_info.get("prompt_per_second", 0.0)
                dn = timings_info.get("draft_n", 0)
                da = timings_info.get("draft_n_accepted", 0)
                mtp_str = f", MTP: {da}/{dn} ({(da/dn*100):.1f}%)" if dn else ""
                print(f"\033[90m[Telemetry] TTFT: {ttft:.2f}s, Prefill: {prps:.1f} tok/s, Eval: {pps:.1f} tok/s{mtp_str}\033[0m")
            elif usage_info:
                p_tok = usage_info.get("prompt_tokens", 0)
                c_tok = usage_info.get("completion_tokens", 0)
                tps = (c_tok / gen_time) if gen_time > 0 and c_tok else 0.0
                print(f"\033[90m[Telemetry] TTFT: {ttft:.2f}s, Prompt: {p_tok} tok, Completion: {c_tok} tok ({tps:.1f} tok/s)\033[0m")
            else:
                print(f"\033[90m[Telemetry] TTFT: {ttft:.2f}s, Total: {t_end - t_start:.2f}s\033[0m")
            sys.stdout.flush()

        raw_full = "".join(full_reply_parts)
        clean_reply = re.sub(r"<(?:think|thought|thinking)>.*?</(?:think|thought|thinking)>", "", raw_full, flags=re.S).strip()
        return clean_reply or raw_full

    except urllib.error.HTTPError as e:
        print(f"\n[ERROR] HTTP {e.code}: {e.read().decode('utf-8', errors='replace')}")
        return None
    except Exception as e:
        print(f"\n[ERROR] Streaming failed: {e}")
        return None

def main():
    endpoints = build_endpoints()
    model_id, api_base, api_key, route_name = select_model(endpoints)
    max_tokens = 4096
    temperature = 0.7
    show_think = True
    system_prompt = ""
    messages = []
    turn = 0

    print_commands(max_tokens, temperature, show_think)

    while True:
        try:
            user_input = input(f"\nYou [turn {turn + 1}]: ").strip()
        except (EOFError, KeyboardInterrupt):
            print("\n[INFO] Chat session ended.")
            break

        if not user_input or user_input in ("/exit", "/quit", "/q"):
            print("[INFO] Goodbye!")
            break
        if user_input == "/help":
            print_commands(max_tokens, temperature, show_think)
            continue
        if user_input == "/clear":
            messages = []
            turn = 0
            print("[INFO] Conversation history cleared.")
            continue
        if user_input == "/model":
            endpoints = build_endpoints()
            model_id, api_base, api_key, route_name = select_model(endpoints)
            messages = []
            turn = 0
            print_commands(max_tokens, temperature, show_think)
            continue
        if user_input == "/route":
            llama_ep, litellm_ep = endpoints[0], endpoints[1]
            if route_name == "LLaMAcpp Direct" and litellm_ep["base"]:
                api_base, api_key, route_name = litellm_ep["base"], litellm_ep["key"], litellm_ep["name"]
            elif route_name == "LiteLLM Gateway" and llama_ep["base"]:
                api_base, api_key, route_name = llama_ep["base"], llama_ep["key"], llama_ep["name"]
            else:
                print("[WARN] Only one inference endpoint is available.")
                continue
            print(f"[INFO] Switched route to: {route_name} ({api_base})")
            continue
        if user_input == "/think":
            show_think = not show_think
            print(f"[INFO] Show thinking process = {'ON' if show_think else 'OFF'}")
            continue
        if user_input.startswith("/system"):
            parts = user_input.split(None, 1)
            if len(parts) == 1:
                print(f"[INFO] Current system prompt: {system_prompt or '(none)'}")
            elif parts[1].lower() in ("clear", "none", "off"):
                system_prompt = ""
                print("[INFO] System prompt cleared.")
            else:
                system_prompt = parts[1]
                print("[INFO] System prompt updated.")
            continue
        if user_input.startswith("/tokens "):
            val = user_input.split(None, 1)[1]
            if val.isdigit() and int(val) > 0:
                max_tokens = int(val)
                print(f"[INFO] max_tokens = {max_tokens}")
            else:
                print("[ERROR] Invalid max_tokens value.")
            continue
        if user_input.startswith("/temp "):
            try:
                temperature = float(user_input.split(None, 1)[1])
                print(f"[INFO] temperature = {temperature}")
            except ValueError:
                print("[ERROR] Invalid temperature.")
            continue
        if user_input in ("/info", "/history"):
            print(f"[INFO] Route : {route_name} ({api_base})")
            print(f"       Model : {model_id}")
            print(f"       Turns : {turn}, max_tokens: {max_tokens}, temp: {temperature}, think: {'ON' if show_think else 'OFF'}")
            continue
        if user_input.startswith("/save"):
            if not messages:
                print("[WARN] No conversation to save.")
                continue
            parts = user_input.split(None, 1)
            target_file = os.path.expanduser(parts[1]) if len(parts) > 1 else os.path.expanduser(f"~/LLM-Chat-{time.strftime('%Y%m%d-%H%M%S')}.txt")
            try:
                with open(target_file, "a", encoding="utf-8") as hf:
                    hf.write(f"\n=== Session Saved: {time.strftime('%Y-%m-%d %H:%M:%S')} | Route: {route_name} | Model: {model_id} ===\n")
                    if system_prompt:
                        hf.write(f"[System]: {system_prompt}\n")
                    for m in messages:
                        role = "You" if m["role"] == "user" else "Assistant"
                        hf.write(f"[{role}]: {m['content']}\n")
                print(f"[INFO] Conversation saved to: {target_file}")
            except OSError as e:
                print(f"[ERROR] Failed to save history: {e}")
            continue

        req_messages = []
        if system_prompt:
            req_messages.append({"role": "system", "content": system_prompt})
        req_messages.extend(messages)
        req_messages.append({"role": "user", "content": user_input})

        reply = stream_chat(api_base, api_key, model_id, req_messages, max_tokens, temperature, show_think)
        if reply is not None:
            messages.append({"role": "user", "content": user_input})
            messages.append({"role": "assistant", "content": reply})
            turn += 1

main()
PYEOF
python3 "$PY_SCRIPT"