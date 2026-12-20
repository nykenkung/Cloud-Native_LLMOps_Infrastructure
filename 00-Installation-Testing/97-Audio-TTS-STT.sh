#!/usr/bin/env bash
# ================================================================================
#  [97] Interactive Audio CLI (CrispASR Kokoro-ONNX TTS + Qwen3-ASR STT + Voice Chat)
#  Auto-discovers CrispASR Direct, LiteLLM Gateway, and LLaMAcpp Direct in K3s.
# ================================================================================
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffplay >/dev/null 2>&1; then
  echo "[INFO] ffmpeg/ffplay not found. Installing via apt-get..."
  sudo apt-get update -y && sudo apt-get install -y ffmpeg
fi

PY_SCRIPT=$(mktemp)
trap 'rm -f "$PY_SCRIPT"' EXIT
cat <<'PYEOF' > "$PY_SCRIPT"
import base64
from dataclasses import dataclass, field
import json
import mimetypes
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any, Optional
import urllib.error
import urllib.request
import uuid

try:
    import readline  # noqa: F401
except ImportError:
    pass

# ==============================================================================
# 1. DATA MODELS & KUBERNETES DISCOVERY
# ==============================================================================
@dataclass
class Endpoint:
    name: str
    base: str
    key: str
    urls: list[str] = field(default_factory=list)

class K8sDiscovery:
    @staticmethod
    def _run_kubectl(args: list[str]) -> str:
        p = subprocess.run(["kubectl", *args], capture_output=True, text=True)
        return p.stdout.strip() if p.returncode == 0 else ""

    @staticmethod
    def clean_base_url(url: str) -> str:
        u = url.strip().rstrip("/")
        if u.endswith("/v1"):
            u = u[:-3]
        return u

    @staticmethod
    def is_lan_host(host: str) -> bool:
        h = host.lower()
        return (
            h.endswith((".sslip.io", ".nip.io", ".local", ".lan"))
            or h.startswith(("192.168.", "10.", "172."))
        )

    @classmethod
    def get_secret_key(cls, ns: str, name: str, key: str) -> str:
        raw = cls._run_kubectl(["get", "secret", "-n", ns, name, "-o", f"jsonpath={{.data['{key}']}}"])
        if not raw:
            return ""
        return base64.b64decode(raw).decode("utf-8", errors="replace").strip()

    @classmethod
    def get_svc_info(cls, ns: str, *svc_names: str) -> tuple[str, str, Optional[int], list[str]]:
        for svc in svc_names:
            out = cls._run_kubectl(["get", "svc", "-n", ns, svc, "-o", "json"])
            if not out:
                continue
            try:
                data = json.loads(out)
                cluster_ip = data.get("spec", {}).get("clusterIP", "")
                if cluster_ip and cluster_ip != "None":
                    ports = data.get("spec", {}).get("ports", [])
                    port = ports[0].get("port") if ports else None
                    lb_ing = data.get("status", {}).get("loadBalancer", {}).get("ingress", [])
                    lb_hosts = [x.get("hostname") or x.get("ip") for x in lb_ing if x.get("hostname") or x.get("ip")]
                    return svc, cluster_ip, port, lb_hosts
            except json.JSONDecodeError:
                continue
        return "", "", None, []

    @classmethod
    def get_external_urls(cls, ns: str, fallback_urls: Optional[list[str]] = None) -> list[tuple[str, str]]:
        lan_urls: list[str] = []
        ext_urls: list[str] = []

        # 1. Check Ingress + nginx server-alias
        ing_out = cls._run_kubectl(["get", "ingress", "-n", ns, "-o", "json"])
        if ing_out:
            try:
                for item in json.loads(ing_out).get("items", []):
                    tls_hosts = {h for t in (item.get("spec", {}).get("tls") or []) for h in (t.get("hosts") or [])}
                    for rule in item.get("spec", {}).get("rules") or []:
                        host = rule.get("host")
                        if host:
                            url = f"{'https' if host in tls_hosts else 'http'}://{host}"
                            (lan_urls if cls.is_lan_host(host) else ext_urls).append(url)
                    aliases = item.get("metadata", {}).get("annotations", {}).get("nginx.ingress.kubernetes.io/server-alias", "")
                    for alias in (a.strip() for a in aliases.split(",") if a.strip()):
                        url = f"http://{alias}"
                        (lan_urls if cls.is_lan_host(alias) else ext_urls).append(url)
            except json.JSONDecodeError:
                pass

        # 2. Check Gateway API HTTPRoute
        hr_out = cls._run_kubectl(["get", "httproute", "-n", ns, "-o", "json"])
        if hr_out:
            try:
                for item in json.loads(hr_out).get("items", []):
                    for host in item.get("spec", {}).get("hostnames") or []:
                        url = f"https://{host}"
                        (lan_urls if cls.is_lan_host(host) else ext_urls).append(url)
            except json.JSONDecodeError:
                pass

        if not lan_urls and not ext_urls and fallback_urls:
            ext_urls.extend(fallback_urls)

        seen: set[str] = set()
        result: list[tuple[str, str]] = []
        for u in lan_urls:
            cu = cls.clean_base_url(u)
            if cu and cu not in seen:
                seen.add(cu)
                result.append((cu, "Ingress - LAN Only"))
        for u in ext_urls:
            cu = cls.clean_base_url(u)
            if cu and cu not in seen:
                seen.add(cu)
                result.append((cu, "External - Public Access"))
        return result

    @classmethod
    def discover_endpoint(
        cls,
        name: str,
        ns: str,
        svc_names: tuple[str, ...],
        default_port: int,
        secret_name: str,
        secret_key: str,
        env_ext_var: str,
        default_ext: str = "",
    ) -> Endpoint:
        api_key = cls.get_secret_key(ns, secret_name, secret_key)
        svc, ip, port, lb_hosts = cls.get_svc_info(ns, *svc_names)
        port = port or default_port
        base = f"http://{ip}:{port}" if ip else ""

        urls: list[str] = []
        if ip:
            urls.append(f"http://{svc}.{ns}.svc:{port} (ClusterDNS - K3s Cluster Pods Only)")
            urls.append(f"http://{ip}:{port} (ClusterIP - Host Only)")
        for h in lb_hosts:
            urls.append(f"http://{h}:{port} (LoadBalancer)")
        env_fallback = [u.strip() for u in os.environ.get(env_ext_var, default_ext).split(",") if u.strip()]
        for u, label in cls.get_external_urls(ns, env_fallback):
            urls.append(f"{u} ({label})")

        return Endpoint(name=name, base=base, key=api_key, urls=urls)

# ==============================================================================
# 2. AUDIO & LLM API CLIENT
# ==============================================================================
class AudioClient:
    SUPPORTED_FORMATS = ("mp3", "wav", "opus", "flac", "aac")

    def __init__(self, crisp_ep: Endpoint, litellm_ep: Endpoint, llama_ep: Endpoint):
        self.crisp_ep = crisp_ep
        self.litellm_ep = litellm_ep
        self.llama_ep = llama_ep
        self.active_audio_ep = crisp_ep if crisp_ep.base else litellm_ep
        self.active_llm_ep = llama_ep if llama_ep.base else litellm_ep

        self.health: Optional[dict[str, Any]] = None
        self.voices: list[dict[str, Any]] = []
        self.tts_model = "thewh1teagle/kokoro-onnx"
        self.stt_model = "cstr/qwen3-asr-0.6b-GGUF"
        self.llm_model = ""

    @staticmethod
    def _get_json(url: str, key: str = "", timeout: int = 6) -> Optional[dict[str, Any]]:
        headers = {"Authorization": f"Bearer {key}"} if key else {}
        req = urllib.request.Request(url, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.loads(r.read().decode("utf-8"))
        except Exception:
            return None

    def refresh_metadata(self) -> None:
        if self.crisp_ep.base:
            self.health = self._get_json(f"{self.crisp_ep.base}/health")
            if self.health:
                if self.health.get("tts_model") not in (None, "", "loading", "failed"):
                    self.tts_model = self.health["tts_model"]
                if self.health.get("stt_model") not in (None, "", "loading", "failed"):
                    self.stt_model = self.health["stt_model"]

            v_resp = self._get_json(f"{self.crisp_ep.base}/v1/audio/voices", self.crisp_ep.key)
            if v_resp and v_resp.get("voices"):
                self.voices = v_resp["voices"]

        # Discover default LLM model for Voice Chat
        if self.active_llm_ep.base:
            m_resp = self._get_json(f"{self.active_llm_ep.base}/v1/models", self.active_llm_ep.key)
            if m_resp and m_resp.get("data"):
                for m in m_resp["data"]:
                    mid = m.get("id", "")
                    if mid and mid not in (self.tts_model, self.stt_model, "*"):
                        self.llm_model = mid
                        break

    @staticmethod
    def _play_wav_powershell(audio_bytes: bytes) -> bool:
        if not shutil.which("powershell.exe"):
            return False
        tmp_wav = None
        try:
            with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
                tf.write(audio_bytes)
                tmp_wav = tf.name
            win_path = subprocess.check_output(["wslpath", "-w", tmp_wav], text=True).strip()
            subprocess.run(
                ["powershell.exe", "-NoProfile", "-Command", f"(New-Object Media.SoundPlayer '{win_path}').PlaySync()"],
                check=False,
            )
            return True
        finally:
            if tmp_wav and os.path.exists(tmp_wav):
                os.remove(tmp_wav)

    def synthesize_tts(
        self,
        text: str,
        voice_id: str,
        speed: float = 1.0,
        fmt: str = "mp3",
        save_path: Optional[str] = None,
        return_bytes: bool = False,
    ) -> Optional[bytes]:
        use_ffplay = shutil.which("ffplay") is not None
        req_fmt = fmt if (save_path or use_ffplay) else "wav"

        payload = json.dumps({
            "model": self.tts_model,
            "input": text,
            "voice": voice_id,
            "response_format": req_fmt,
            "speed": speed,
        }).encode("utf-8")

        req = urllib.request.Request(
            f"{self.active_audio_ep.base}/v1/audio/speech",
            data=payload,
            headers={
                "Authorization": f"Bearer {self.active_audio_ep.key}",
                "Content-Type": "application/json",
            },
        )

        t0 = time.perf_counter()
        t_first: Optional[float] = None
        total_bytes = 0
        collected = bytearray() if (return_bytes or save_path or not use_ffplay) else None

        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
                ff_proc = None
                if use_ffplay and not save_path:
                    ff_proc = subprocess.Popen(
                        ["ffplay", "-nodisp", "-autoexit", "-loglevel", "error", "-i", "pipe:0"],
                        stdin=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                    )

                try:
                    while True:
                        chunk = resp.read(4096)
                        if not chunk:
                            break
                        if t_first is None:
                            t_first = time.perf_counter()
                        total_bytes += len(chunk)
                        if collected is not None:
                            collected.extend(chunk)
                        if ff_proc and ff_proc.stdin:
                            try:
                                ff_proc.stdin.write(chunk)
                                ff_proc.stdin.flush()
                            except BrokenPipeError:
                                pass
                except KeyboardInterrupt:
                    print("\n\033[33m[Interrupted by user]\033[0m")
                    if ff_proc:
                        ff_proc.terminate()
                finally:
                    if ff_proc:
                        if ff_proc.stdin:
                            try:
                                ff_proc.stdin.close()
                            except Exception:
                                pass
                        ff_proc.wait()
                        if ff_proc.returncode != 0 and collected is not None and req_fmt == "wav":
                            self._play_wav_powershell(bytes(collected))

            t_end = time.perf_counter()
            ttfa = (t_first - t0) if t_first else 0.0

            if save_path and collected is not None:
                with open(save_path, "wb") as f:
                    f.write(collected)
                print(f"\033[90m[Telemetry] Saved {total_bytes:,} B -> {save_path} (TTFA: {ttfa:.2f}s, Total: {t_end - t0:.2f}s)\033[0m")
            elif not use_ffplay and collected is not None:
                print(f"\033[90m[Telemetry] Synthesized {total_bytes:,} B (TTFA: {ttfa:.2f}s, Total: {t_end - t0:.2f}s)\033[0m")
                if not self._play_wav_powershell(bytes(collected)):
                    print("[WARN] No local audio output device available.")
            else:
                print(f"\033[90m[Telemetry] Format: {req_fmt}, Size: {total_bytes:,} B, TTFA: {ttfa:.2f}s, Total: {t_end - t0:.2f}s\033[0m")

            return bytes(collected) if collected is not None else None

        except urllib.error.HTTPError as e:
            print(f"[ERROR] TTS HTTP {e.code}: {e.read().decode('utf-8', errors='replace')}")
            return None
        except Exception as e:
            print(f"[ERROR] TTS failed: {e}")
            return None

    def transcribe_bytes(
        self,
        audio_bytes: bytes,
        filename: str = "audio.wav",
        language: str = "auto",
        response_format: str = "verbose_json",
    ) -> Optional[str]:
        boundary = f"----CrispASR{uuid.uuid4().hex}"
        mime_type = mimetypes.guess_type(filename)[0] or "application/octet-stream"

        fields = {"model": self.stt_model, "response_format": response_format}
        if language and language.lower() != "auto":
            fields["language"] = language

        parts: list[bytes] = []
        for k, v in fields.items():
            parts.append(f"--{boundary}\r\n".encode("utf-8"))
            parts.append(f'Content-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode("utf-8"))

        safe_name = os.path.basename(filename).replace('"', "_")
        parts.append(f"--{boundary}\r\n".encode("utf-8"))
        parts.append(f'Content-Disposition: form-data; name="file"; filename="{safe_name}"\r\n'.encode("utf-8"))
        parts.append(f"Content-Type: {mime_type}\r\n\r\n".encode("utf-8"))
        parts.append(audio_bytes)
        parts.append(f"\r\n--{boundary}--\r\n".encode("utf-8"))

        req = urllib.request.Request(
            f"{self.active_audio_ep.base}/v1/audio/transcriptions",
            data=b"".join(parts),
            headers={
                "Authorization": f"Bearer {self.active_audio_ep.key}",
                "Content-Type": f"multipart/form-data; boundary={boundary}",
            },
        )

        t0 = time.perf_counter()
        try:
            with urllib.request.urlopen(req, timeout=300) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
            elapsed = time.perf_counter() - t0

            if response_format in ("srt", "vtt", "text"):
                print(f"\n\033[32m[STT Result ({response_format})]\033[0m\n{raw}")
                print(f"\033[90m[Telemetry] Process: {elapsed:.2f}s\033[0m")
                return raw

            data = json.loads(raw)
            text = str(data.get("text", "")).strip()
            det_lang = data.get("language", language)
            dur = data.get("duration")
            print(f"\n\033[32m[STT Result]\033[0m\n{text}")
            dur_str = f", Audio: {dur:.2f}s" if isinstance(dur, (int, float)) else ""
            print(f"\033[90m[Telemetry] Lang: {det_lang}{dur_str}, Process: {elapsed:.2f}s\033[0m")
            return text
        except urllib.error.HTTPError as e:
            print(f"[ERROR] STT HTTP {e.code}: {e.read().decode('utf-8', errors='replace')}")
            return None
        except Exception as e:
            print(f"[ERROR] STT failed: {e}")
            return None

    @staticmethod
    def record_mic_wav(seconds: int = 5) -> Optional[bytes]:
        print(f"[INFO] Recording from microphone for {seconds}s... Speak now!")
        for drv, dev in (("pulse", "default"), ("alsa", "default")):
            cmd = [
                "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                "-f", drv, "-i", dev, "-t", str(seconds),
                "-ar", "16000", "-ac", "1", "-f", "wav", "pipe:1",
            ]
            p = subprocess.run(cmd, capture_output=True)
            if p.returncode == 0 and len(p.stdout) > 44:
                print(f"[OK] Recorded {len(p.stdout):,} B via {drv}.")
                return p.stdout
        print("[FAIL] Microphone recording failed (no PulseAudio/ALSA input device available).")
        return None

    def stream_llm_reply(self, messages: list[dict[str, str]]) -> Optional[str]:
        if not self.active_llm_ep.base or not self.llm_model:
            print("[FAIL] No active LLM endpoint/model found for Voice Chat.")
            return None

        payload = json.dumps({
            "model": self.llm_model,
            "messages": messages,
            "temperature": 0.7,
            "max_tokens": 1024,
            "stream": True,
        }).encode("utf-8")

        req = urllib.request.Request(
            f"{self.active_llm_ep.base}/v1/chat/completions",
            data=payload,
            headers={
                "Authorization": f"Bearer {self.active_llm_ep.key}",
                "Content-Type": "application/json",
                "Accept": "text/event-stream",
            },
        )

        full_parts: list[str] = []
        sys.stdout.write(f"\n\033[32m[LLM: {self.llm_model}]\033[0m\n")
        sys.stdout.flush()

        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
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
                    choices = chunk.get("choices") or []
                    if not choices:
                        continue
                    tok = (choices[0].get("delta") or {}).get("content")
                    if tok:
                        full_parts.append(tok)
                        sys.stdout.write(tok)
                        sys.stdout.flush()
            sys.stdout.write("\n")
            raw_reply = "".join(full_parts)
            clean_reply = re.sub(r"<(?:think|thought|thinking)>.*?</(?:think|thought|thinking)>", "", raw_reply, flags=re.S).strip()
            return clean_reply or raw_reply
        except Exception as e:
            print(f"\n[ERROR] LLM request failed: {e}")
            return None

# ==============================================================================
# 3. INTERACTIVE CLI APPLICATION
# ==============================================================================
class AudioCLI:
    def __init__(self, client: AudioClient):
        self.client = client
        self.current_voice: dict[str, Any] = {}
        self.speed: float = 1.0
        self.tts_fmt: str = "mp3"
        self.chat_history: list[dict[str, str]] = []

    def print_banner(self) -> None:
        print("")
        print("=" * 86)
        print(" [97] Interactive Audio CLI (CrispASR Kokoro-ONNX TTS + Qwen3-ASR STT + Voice Chat)")
        print("=" * 86)

        for ep in (self.client.crisp_ep, self.client.litellm_ep, self.client.llama_ep):
            print(f"\n[{ep.name}]")
            if ep.urls:
                for u in ep.urls:
                    print(f"  API : {u}")
            else:
                print("  API : [Not Found]")

        print("\n[Engine Status]")
        h = self.client.health
        if h:
            print(f"  TTS Engine : {h.get('tts_engine')} | Model: {self.client.tts_model} (threads={h.get('tts_threads')})")
            print(f"  STT Engine : {h.get('stt_engine')} | Model: {self.client.stt_model} (threads={h.get('stt_threads')})")
            print(
                f"  Features   : Voices={h.get('voices_loaded', len(self.client.voices))} | "
                f"Misaki ZH={'ON' if h.get('misaki_zh') else 'OFF'} | "
                f"Misaki JA={'ON' if h.get('misaki_ja') else 'OFF'} | "
                f"Rules={'ON' if h.get('rules_loaded') else 'OFF'}"
            )
        else:
            print("  [WARN] CrispASR /health unreachable.")
        if self.client.llm_model:
            print(f"  Voice Chat : {self.client.active_llm_ep.name} -> {self.client.llm_model}")

    def select_voice(self) -> dict[str, Any]:
        if not self.client.voices:
            print("[FAIL] No voices returned from CrispASR /v1/audio/voices.")
            sys.exit(1)

        grouped: dict[str, list[dict[str, Any]]] = {}
        for v in self.client.voices:
            grouped.setdefault(v.get("language", "other"), []).append(v)

        ordered: list[dict[str, Any]] = []
        lang_order = ["en-us", "en-gb", "cmn", "ja", "es", "fr-fr", "hi", "it", "pt-br"]
        all_langs = lang_order + [l for l in grouped if l not in lang_order]

        print("\n" + "-" * 86)
        print(" Available TTS Voices:")
        for lang in all_langs:
            if lang not in grouped:
                continue
            print(f"  --- {lang.upper()} ---")
            for v in grouped[lang]:
                ordered.append(v)
                mark = "*" if self.current_voice.get("id") == v["id"] else " "
                print(f"  {mark}{len(ordered):2d}) {v['id']:<15} | {v.get('gender', ''):<6} | {v.get('name', v['id'])}")

        default_idx = 1
        if self.current_voice:
            for i, v in enumerate(ordered, 1):
                if v["id"] == self.current_voice.get("id"):
                    default_idx = i
                    break

        while True:
            try:
                sel = input(f"Select voice [1-{len(ordered)} or voice_id, Default={default_idx} ({ordered[default_idx - 1]['id']}), Q=Quit]: ").strip()
            except (EOFError, KeyboardInterrupt):
                print("\n[INFO] Cancelled.")
                sys.exit(0)
            if sel.upper() == "Q":
                sys.exit(0)
            if sel == "":
                return ordered[default_idx - 1]
            if sel.isdigit() and 1 <= int(sel) <= len(ordered):
                return ordered[int(sel) - 1]
            for v in ordered:
                if v["id"].lower() == sel.lower():
                    return v
            print("[ERROR] Invalid voice selection.")

    def print_commands(self) -> None:
        voice_id = self.current_voice.get("id", "N/A")
        print("")
        print("-" * 86)
        print(f" [Commands] (Voice: {voice_id}, Speed: {self.speed}x, Format: {self.tts_fmt}). Type text to speak")
        print("   /save <Filename> \"Text\"   Synthesize TTS and save file (.mp3/.wav/.opus/.flac/.aac)")
        print("   /stt  <Filename> [Language] [Subtitle]")
        print("      Transcribe STT audio/video (Default Language: auto, Subtitle: verbose_json/text/srt/vtt)")
        print("   /rec  [Second] [Language]")
        print("      Record from mic and transcribe to text (Default: 5 seconds, auto language)")
        print("   /roundtrip \"Text\"         TTS -> Play -> STT verification test")
        print("   /chat \"Text\"              Text -> LLM -> TTS spoken answer")
        print("   /chatrec [Second] [Language]    Mic -> STT -> LLM -> TTS full voice conversation")
        print("   /voice      Switch TTS voice              /route            Toggle Direct/Gateway")
        print("   /speed <?>  Set speech speed (0.5-2.0)    /format <Format>  mp3/wav/opus/flac/aac")
        print("   /clear      Clear chat history            /health           Show CrispASR /health")
        print("   /info       Show route/voice/info         /help             Show this command list")
        print("   /exit       Exit (or Blank Enter)")
        print("-" * 86)

    def _run_voice_chat_turn(self, user_text: str) -> None:
        self.chat_history.append({"role": "user", "content": user_text})
        reply = self.client.stream_llm_reply(self.chat_history)
        if reply:
            self.chat_history.append({"role": "assistant", "content": reply})
            self.client.synthesize_tts(reply, self.current_voice["id"], self.speed, self.tts_fmt)

    def handle_command(self, line: str) -> bool:
        if line in ("/exit", "/quit", "/q"):
            print("[INFO] Goodbye!")
            return False

        if line == "/help":
            self.print_commands()
            return True

        if line == "/voice":
            self.current_voice = self.select_voice()
            print(f"[INFO] Voice = {self.current_voice['id']} ({self.current_voice.get('name', '')})")
            self.print_commands()
            return True

        if line.startswith("/speed "):
            try:
                self.speed = max(0.5, min(2.0, float(line.split(None, 1)[1])))
                print(f"[INFO] speed = {self.speed}x")
            except ValueError:
                print("[ERROR] Invalid speed. Use a number between 0.5 and 2.0.")
            return True

        if line.startswith("/format "):
            fmt = line.split(None, 1)[1].strip().lower()
            if fmt in self.client.SUPPORTED_FORMATS:
                self.tts_fmt = fmt
                print(f"[INFO] format = {self.tts_fmt}")
            else:
                print(f"[ERROR] Supported formats: {', '.join(self.client.SUPPORTED_FORMATS)}")
            return True

        if line == "/route":
            if self.client.active_audio_ep is self.client.crisp_ep and self.client.litellm_ep.base:
                self.client.active_audio_ep = self.client.litellm_ep
            elif self.client.active_audio_ep is self.client.litellm_ep and self.client.crisp_ep.base:
                self.client.active_audio_ep = self.client.crisp_ep
            else:
                print("[WARN] Only one audio endpoint is available.")
                return True
            print(f"[INFO] Switched route to: {self.client.active_audio_ep.name} ({self.client.active_audio_ep.base})")
            return True

        if line == "/clear":
            self.chat_history.clear()
            print("[INFO] Voice Chat history cleared.")
            return True

        if line == "/health":
            h = self.client._get_json(f"{self.client.crisp_ep.base}/health") if self.client.crisp_ep.base else None
            print(json.dumps(h, indent=2, ensure_ascii=False) if h else "[FAIL] /health unreachable.")
            return True

        if line == "/info":
            print(f"[INFO] Route      : {self.client.active_audio_ep.name} ({self.client.active_audio_ep.base})")
            print(f"       TTS        : {self.client.tts_model} | Voice: {self.current_voice['id']} | {self.speed}x | {self.tts_fmt}")
            print(f"       STT        : {self.client.stt_model}")
            print(f"       Voice Chat : {self.client.active_llm_ep.name} | Model: {self.client.llm_model or 'N/A'} | Turns: {len(self.chat_history) // 2}")
            return True

        if line.startswith("/save "):
            try:
                args = shlex.split(line)
            except ValueError as e:
                print(f"[ERROR] Parse error: {e}")
                return True
            if len(args) < 3:
                print("[ERROR] Usage: /save <output_file> <text>")
                return True
            out_file = os.path.expanduser(args[1])
            txt = " ".join(args[2:])
            ext = os.path.splitext(out_file)[1].lstrip(".").lower()
            fmt = ext if ext in self.client.SUPPORTED_FORMATS else self.tts_fmt
            self.client.synthesize_tts(txt, self.current_voice["id"], self.speed, fmt=fmt, save_path=out_file)
            return True

        if line.startswith("/stt "):
            try:
                args = shlex.split(line)
            except ValueError as e:
                print(f"[ERROR] Parse error: {e}")
                return True
            if len(args) < 2:
                print("[ERROR] Usage: /stt <file_path> [lang=auto] [format=verbose_json|text|srt|vtt]")
                return True
            fpath = os.path.expanduser(args[1])
            lang = args[2] if len(args) >= 3 else "auto"
            rfmt = args[3] if len(args) >= 4 else "verbose_json"
            if not os.path.isfile(fpath):
                print(f"[ERROR] File not found: {fpath}")
                return True
            with open(fpath, "rb") as f:
                raw_bytes = f.read()
            print(f"[INFO] Transcribing {os.path.basename(fpath)} ({len(raw_bytes):,} B) via {self.client.active_audio_ep.name}...")
            res = self.client.transcribe_bytes(raw_bytes, fpath, lang, rfmt)
            if res and rfmt in ("srt", "vtt"):
                sub_path = f"{os.path.splitext(fpath)[0]}.{rfmt}"
                with open(sub_path, "w", encoding="utf-8") as sf:
                    sf.write(res)
                print(f"[OK] Subtitle saved -> {sub_path}")
            return True

        if line == "/rec" or line.startswith("/rec "):
            parts = line.split()
            secs = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 5
            lang = parts[2] if len(parts) >= 3 else "auto"
            wav_data = self.client.record_mic_wav(secs)
            if wav_data:
                self.client.transcribe_bytes(wav_data, "mic.wav", lang, "verbose_json")
            return True

        if line.startswith("/roundtrip "):
            txt = line.split(None, 1)[1].strip()
            if not txt:
                print("[ERROR] Usage: /roundtrip <text>")
                return True
            print(f"[INFO] Step 1/2: Synthesizing & playing TTS ({self.current_voice['id']})...")
            audio_bytes = self.client.synthesize_tts(txt, self.current_voice["id"], self.speed, fmt="wav", return_bytes=True)
            if audio_bytes:
                print("[INFO] Step 2/2: Transcribing synthesized audio via STT...")
                self.client.transcribe_bytes(audio_bytes, "roundtrip.wav", "auto", "verbose_json")
            return True

        if line.startswith("/chat "):
            txt = line.split(None, 1)[1].strip()
            if txt:
                self._run_voice_chat_turn(txt)
            return True

        if line == "/chatrec" or line.startswith("/chatrec "):
            parts = line.split()
            secs = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 5
            lang = parts[2] if len(parts) >= 3 else "auto"
            wav_data = self.client.record_mic_wav(secs)
            if wav_data:
                user_text = self.client.transcribe_bytes(wav_data, "mic.wav", lang, "verbose_json")
                if user_text:
                    self._run_voice_chat_turn(user_text)
            return True

        print(f"[ERROR] Unknown command: {line.split()[0]} (type /help for commands)")
        return True

    def run(self) -> None:
        self.print_banner()
        self.current_voice = self.select_voice()

        print(f"\n[OK] Route : {self.client.active_audio_ep.name} ({self.client.active_audio_ep.base})")
        print(f"     Voice : {self.current_voice['id']} ({self.current_voice.get('name', '')}) | {self.speed}x | {self.tts_fmt}")
        self.print_commands()

        while True:
            try:
                user_input = input(f"\nAudio [{self.client.active_audio_ep.name} | {self.current_voice['id']}] (Blank to Quit): ").strip()
            except (EOFError, KeyboardInterrupt):
                print("\n[INFO] Audio session ended.")
                break

            if not user_input:
                print("[INFO] Goodbye!")
                break

            if user_input.startswith("/"):
                if not self.handle_command(user_input):
                    break
            else:
                self.client.synthesize_tts(user_input, self.current_voice["id"], self.speed, self.tts_fmt)

def main() -> None:
    crisp_ep = K8sDiscovery.discover_endpoint(
        name="CrispASR Direct",
        ns="crispasr",
        svc_names=("crispasr-svc",),
        default_port=8000,
        secret_name="my-crispasr-secret",
        secret_key="api-key",
        env_ext_var="CRISPASR_EXTERNAL_URL",
        default_ext="https://audio.kung.nyc",
    )
    litellm_ep = K8sDiscovery.discover_endpoint(
        name="LiteLLM Gateway",
        ns="litellm",
        svc_names=("litellm-svc", "litellm"),
        default_port=4000,
        secret_name="my-litellm-postgres-secret",
        secret_key="master-key",
        env_ext_var="LITELLM_EXTERNAL_URL",
        default_ext="https://api.kung.nyc",
    )
    llama_ep = K8sDiscovery.discover_endpoint(
        name="LLaMAcpp Direct",
        ns="llamacpp-rocm",
        svc_names=("llamacpp-rocm-svc",),
        default_port=8080,
        secret_name="my-llamacpp-secret",
        secret_key="api-key",
        env_ext_var="LLAMACPP_EXTERNAL_URL",
    )

    if not crisp_ep.base and not litellm_ep.base:
        print("[FAIL] Neither CrispASR Direct nor LiteLLM Gateway service was found in K3s.")
        sys.exit(1)

    client = AudioClient(crisp_ep, litellm_ep, llama_ep)
    client.refresh_metadata()
    AudioCLI(client).run()

if __name__ == "__main__":
    main()
PYEOF
python3 "$PY_SCRIPT"