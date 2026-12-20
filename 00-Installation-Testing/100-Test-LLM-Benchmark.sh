#!/usr/bin/env bash
# ========================================================================================
#  [100] LLM 30-Test Benchmark Suite
#  Baseline: Qwen/Qwen4-35B-A3B Official 30-Benchmark Matrix
# ========================================================================================
set -uo pipefail

# ========================================================================================
#  USER CONFIGURATION
#  - Direct K3s LLaMAcpp-ROCm  : API_BASE_URL="k3s"
#  - OpenAI API Gateway        : API_BASE_URL="https://api.kung.nyc/v1"
#  - Windows Lemonade          : API_BASE_URL="http://<TAILSCALE_IP>:13305/api/v1"
# ========================================================================================
export API_BASE_URL=""
export API_KEY=""
export MODEL_ID=""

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
import ast
import base64
import getpass
import json
import math
import os
import re
import struct
import subprocess
import sys
import tempfile
import time
import unicodedata
import urllib.error
import urllib.request
import zlib


# ==============================================================================
# 1. Endpoint & Model Discovery
# ==============================================================================
WIDTH = 120
STREAM_BOX_LINES = 20

API_BASE_URL = ""
API_KEY = ""
MODEL_ID = ""
IS_LLAMACPP = False


def get_secret_key(ns, name, key):
    p = subprocess.run(
        ["kubectl", "get", "secret", "-n", ns, name, "-o", f"jsonpath={{.data['{key}']}}"],
        capture_output=True, text=True
    )
    if p.returncode == 0 and p.stdout.strip():
        return base64.b64decode(p.stdout.strip()).decode("utf-8", errors="replace").strip()
    return ""


def get_svc_ip(ns, svc):
    p = subprocess.run(
        ["kubectl", "get", "svc", "-n", ns, svc, "-o", "jsonpath={.spec.clusterIP}"],
        capture_output=True, text=True
    )
    return p.stdout.strip() if p.returncode == 0 else ""


def resolve_connection():
    global API_BASE_URL, API_KEY, MODEL_ID, IS_LLAMACPP

    raw_base = os.environ.get("API_BASE_URL", "").strip()
    raw_key = os.environ.get("API_KEY", "").strip()
    MODEL_ID = os.environ.get("MODEL_ID", "").strip()

    if not raw_base:
        raw_base = input("Enter OpenAI-compatible API Base URL (e.g. https://api.kung.nyc/v1), Blank for Direct LLaMAcpp: ").strip()

    if not raw_base or raw_base.lower() == "k3s":
        IS_LLAMACPP = True
        ip = get_svc_ip("llamacpp-rocm", "llamacpp-rocm-svc")
        if not ip:
            print("[FAIL] Could not discover K8s service llamacpp-rocm/llamacpp-rocm-svc.")
            sys.exit(1)
        API_BASE_URL = f"http://{ip}:8080/v1"
        API_KEY = raw_key or get_secret_key("llamacpp-rocm", "my-llamacpp-secret", "api-key")
    else:
        API_BASE_URL = raw_base.rstrip("/")
        if raw_key:
            API_KEY = raw_key
        elif "kung.nyc" in API_BASE_URL or ":13305" in API_BASE_URL:
            API_KEY = get_secret_key("litellm", "my-litellm-postgres-secret", "master-key")

    if not API_KEY:
        API_KEY = getpass.getpass(f"Enter API Key for {API_BASE_URL} (leave blank if none): ").strip()


def auth_headers():
    headers = {"Content-Type": "application/json"}
    if API_KEY:
        headers["Authorization"] = f"Bearer {API_KEY}"
    return headers


def select_model():
    global MODEL_ID
    try:
        req = urllib.request.Request(f"{API_BASE_URL}/models", headers=auth_headers())
        with urllib.request.urlopen(req, timeout=10) as r:
            payload = json.loads(r.read().decode("utf-8"))
            models = [m.get("id") for m in payload.get("data", []) if m.get("id")]
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace").strip()
        print(f"[FAIL] Cannot reach {API_BASE_URL}/models: HTTP {e.code} {body}")
        return None
    except Exception as e:
        print(f"[FAIL] Cannot reach {API_BASE_URL}/models: {e}")
        return None

    if not models:
        print(f"[FAIL] No models returned by {API_BASE_URL}/models.")
        return None

    if MODEL_ID:
        if MODEL_ID not in models:
            print(f"[WARN] Configured MODEL_ID '{MODEL_ID}' not in /models list; proceeding anyway.")
        return MODEL_ID

    if len(models) == 1:
        MODEL_ID = models[0]
        return MODEL_ID

    print("\nAvailable models:")
    for idx, mid in enumerate(models, 1):
        print(f"  [{idx}] {mid}")
    while True:
        pick = input(f"Select model [1-{len(models)}] (Enter for 1): ").strip()
        if not pick:
            MODEL_ID = models[0]
            return MODEL_ID
        if pick.isdigit() and 1 <= int(pick) <= len(models):
            MODEL_ID = models[int(pick) - 1]
            return MODEL_ID
        print("[ERROR] Invalid selection.")


# ==============================================================================
# 2. Fixed 20-Line Top-Down Scrolling Stream Box (CJK-Safe + Live Token Counter)
# ==============================================================================
def char_display_width(ch):
    if ch == "\t":
        return 4
    if ord(ch) < 32 or unicodedata.combining(ch):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


def pad_to_width(s, target_w):
    w = sum(char_display_width(ch) for ch in s)
    if w >= target_w:
        return s
    return s + (" " * (target_w - w))


def truncate_to_width(s, max_w):
    out = []
    w = 0
    for ch in s:
        cw = char_display_width(ch)
        if w + cw > max_w:
            break
        out.append(ch)
        w += cw
    return "".join(out), w


class StreamBox:
    def __init__(self, title, width=WIDTH, height=STREAM_BOX_LINES):
        self.title = title
        self.width = width
        self.height = height
        self.inner_w = width - 4
        self.is_tty = sys.stdout.isatty()
        self.lines = [""]
        self.cur_w = 0
        self.rendered = False
        self.last_draw = 0.0
        self.total_rows = height + 2
        self.tokens = 0
        self.t_start = time.monotonic()

    def _append_char(self, ch):
        if ch == "\r":
            return
        if ch == "\n":
            self.lines.append("")
            self.cur_w = 0
            return
        if ch == "\t":
            for _ in range(4):
                self._append_char(" ")
            return
        cw = char_display_width(ch)
        if cw == 0:
            return
        if self.cur_w + cw > self.inner_w:
            self.lines.append(ch)
            self.cur_w = cw
        else:
            self.lines[-1] += ch
            self.cur_w += cw

    def feed(self, text, add_tokens=0):
        self.tokens += add_tokens
        if text:
            for ch in text:
                self._append_char(ch)
        if self.is_tty:
            now = time.monotonic()
            if not self.rendered or (now - self.last_draw) >= 0.03:
                self.render()
                self.last_draw = now

    def render(self):
        if not self.is_tty:
            return
        if len(self.lines) <= self.height:
            visible = self.lines + [""] * (self.height - len(self.lines))
        else:
            visible = self.lines[-self.height:]

        elapsed = max(time.monotonic() - self.t_start, 1e-6)
        tps = self.tokens / elapsed
        stats = f" {self.tokens:5d} tok | {tps:5.1f} tok/s | {elapsed:5.1f}s "
        stats_w = sum(char_display_width(c) for c in stats)

        avail_title_w = max(0, self.width - 4 - stats_w)
        title_str, title_w = truncate_to_width(f" {self.title} ", avail_title_w)
        dash_rem = max(0, self.width - 2 - title_w - stats_w)

        top = f"┌{title_str}{'─' * dash_rem}{stats}┐"
        bot = f"└{'─' * (self.width - 2)}┘"

        buf = []
        if self.rendered:
            buf.append(f"\033[{self.total_rows}A\r")
        buf.append(f"\033[2K{top}\n")
        for ln in visible:
            buf.append(f"\033[2K│ {pad_to_width(ln, self.inner_w)} │\n")
        buf.append(f"\033[2K{bot}\n")

        sys.stdout.write("".join(buf))
        sys.stdout.flush()
        self.rendered = True

    def close(self):
        if self.is_tty and self.rendered:
            sys.stdout.write(f"\033[{self.total_rows}A\r\033[J")
            sys.stdout.flush()
            self.rendered = False


# ==============================================================================
# 3. Pure-Python Canvas & Bitmap Font PNG Engine (Vision Tests)
# ==============================================================================
FONT_5X7 = {
    "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
    "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
    "2": ["01110", "10001", "00001", "00110", "01000", "10000", "11111"],
    "3": ["11110", "00001", "00001", "01110", "00001", "00001", "11110"],
    "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
    "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
    "6": ["01110", "10000", "11110", "10001", "10001", "10001", "01110"],
    "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
    "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
    "9": ["01110", "10001", "10001", "01111", "00001", "00001", "01110"],
    "A": ["01110", "10001", "10001", "11111", "10001", "10001", "10001"],
    "B": ["11110", "10001", "10001", "11110", "10001", "10001", "11110"],
    "C": ["01110", "10001", "10000", "10000", "10000", "10001", "01110"],
    "D": ["11100", "10010", "10001", "10001", "10001", "10010", "11100"],
    "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
    "I": ["01110", "00100", "00100", "00100", "00100", "00100", "01110"],
    "M": ["10001", "11011", "10101", "10001", "10001", "10001", "10001"],
    "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
    "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
    ":": ["00000", "00100", "00100", "00000", "00100", "00100", "00000"],
    "-": ["00000", "00000", "00000", "11111", "00000", "00000", "00000"],
    " ": ["00000", "00000", "00000", "00000", "00000", "00000", "00000"],
}


class Canvas:
    def __init__(self, w, h, bg=(255, 255, 255)):
        self.w, self.h = w, h
        self.buf = bytearray(bg * (w * h))

    def set_px(self, x, y, col):
        if 0 <= x < self.w and 0 <= y < self.h:
            i = (y * self.w + x) * 3
            self.buf[i:i + 3] = bytes(col)

    def rect(self, x0, y0, x1, y1, col):
        for y in range(max(0, y0), min(self.h, y1)):
            for x in range(max(0, x0), min(self.w, x1)):
                self.set_px(x, y, col)

    def circle(self, cx, cy, r, col, outline=None):
        r2 = r * r
        in2 = (r - outline) ** 2 if outline else -1
        for y in range(int(cy - r - 1), int(cy + r + 2)):
            for x in range(int(cx - r - 1), int(cx + r + 2)):
                d2 = (x - cx) ** 2 + (y - cy) ** 2
                if d2 <= r2 and (outline is None or d2 >= in2):
                    self.set_px(x, y, col)

    def line(self, x0, y0, x1, y1, col, thickness=1):
        steps = max(abs(int(x1 - x0)), abs(int(y1 - y0)), 1) * 2
        for s in range(steps + 1):
            t = s / steps
            px = int(round(x0 + (x1 - x0) * t))
            py = int(round(y0 + (y1 - y0) * t))
            if thickness <= 1:
                self.set_px(px, py, col)
            else:
                self.circle(px, py, thickness / 2.0, col)

    def triangle(self, p1, p2, p3, col):
        minx = max(0, int(min(p1[0], p2[0], p3[0])))
        maxx = min(self.w - 1, int(max(p1[0], p2[0], p3[0])))
        miny = max(0, int(min(p1[1], p2[1], p3[1])))
        maxy = min(self.h - 1, int(max(p1[1], p2[1], p3[1])))

        def sign(a, b, c):
            return (a[0] - c[0]) * (b[1] - c[1]) - (b[0] - c[0]) * (a[1] - c[1])

        for y in range(miny, maxy + 1):
            for x in range(minx, maxx + 1):
                d1 = sign((x, y), p1, p2)
                d2 = sign((x, y), p2, p3)
                d3 = sign((x, y), p3, p1)
                has_neg = (d1 < 0) or (d2 < 0) or (d3 < 0)
                has_pos = (d1 > 0) or (d2 > 0) or (d3 > 0)
                if not (has_neg and has_pos):
                    self.set_px(x, y, col)

    def text(self, x, y, s, col=(0, 0, 0), scale=2):
        cx = x
        for ch in s.upper():
            glyph = FONT_5X7.get(ch, FONT_5X7[" "])
            for ry, row in enumerate(glyph):
                for rx, bit in enumerate(row):
                    if bit == "1":
                        self.rect(
                            cx + rx * scale, y + ry * scale,
                            cx + (rx + 1) * scale, y + (ry + 1) * scale, col
                        )
            cx += 6 * scale

    def to_png_b64(self):
        raw = bytearray()
        stride = self.w * 3
        for y in range(self.h):
            raw.append(0)
            raw.extend(self.buf[y * stride:(y + 1) * stride])

        def chunk(tag, data):
            crc = zlib.crc32(tag + data) & 0xFFFFFFFF
            return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

        ihdr = struct.pack(">IIBBBBB", self.w, self.h, 8, 2, 0, 0, 0)
        png = (
            b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
            + chunk(b"IEND", b"")
        )
        return "data:image/png;base64," + base64.b64encode(png).decode("ascii")


def img_analog_clock_0440():
    c = Canvas(256, 256, (255, 255, 255))
    cx, cy, R = 128, 128, 108
    c.circle(cx, cy, R, (20, 20, 20), outline=4)
    for h in range(12):
        ang = math.radians(h * 30 - 90)
        r0 = R - (18 if h % 3 == 0 else 10)
        r1 = R - 4
        c.line(
            cx + r0 * math.cos(ang), cy + r0 * math.sin(ang),
            cx + r1 * math.cos(ang), cy + r1 * math.sin(ang),
            (20, 20, 20), thickness=3 if h % 3 == 0 else 1.5
        )
    c.text(116, 40, "12", (20, 20, 20), scale=2)
    c.text(204, 121, "3", (20, 20, 20), scale=2)
    c.text(123, 198, "6", (20, 20, 20), scale=2)
    c.text(44, 121, "9", (20, 20, 20), scale=2)
    h_ang = math.radians(140 - 90)
    m_ang = math.radians(240 - 90)
    c.line(cx, cy, cx + 52 * math.cos(h_ang), cy + 52 * math.sin(h_ang), (10, 10, 10), thickness=6)
    c.line(cx, cy, cx + 84 * math.cos(m_ang), cy + 84 * math.sin(m_ang), (200, 30, 30), thickness=3)
    c.circle(cx, cy, 6, (10, 10, 10))
    return c.to_png_b64()


def img_maze_5x5():
    maze = [
        [0, 0, 0, 1, 0],
        [1, 1, 0, 1, 0],
        [0, 0, 0, 1, 0],
        [0, 1, 1, 1, 0],
        [0, 0, 0, 0, 0],
    ]
    cell, pad = 48, 10
    c = Canvas(5 * cell + 2 * pad, 5 * cell + 2 * pad, (240, 240, 240))
    for r in range(5):
        for col in range(5):
            x0, y0 = pad + col * cell, pad + r * cell
            if (r, col) == (0, 0):
                fill = (30, 180, 50)
            elif (r, col) == (4, 4):
                fill = (220, 35, 35)
            elif maze[r][col] == 1:
                fill = (20, 20, 20)
            else:
                fill = (255, 255, 255)
            c.rect(x0 + 2, y0 + 2, x0 + cell - 2, y0 + cell - 2, fill)
    return c.to_png_b64()


def img_chart_arithmetic():
    c = Canvas(320, 240, (255, 255, 255))
    x_left, x_right = 58, 300
    y_bot, y_top = 200, 20
    for val in range(0, 101, 20):
        y = int(y_bot - val * 1.8)
        c.line(x_left, y, x_right, y, (200, 200, 200), thickness=1)
        c.text(8 if val == 100 else (20 if val > 0 else 32), y - 6, str(val), (30, 30, 30), scale=2)
    c.line(x_left, y_top, x_left, y_bot, (20, 20, 20), thickness=2)
    c.line(x_left, y_bot, x_right, y_bot, (20, 20, 20), thickness=2)
    bars = [
        ("A", 30, (220, 50, 50)),
        ("B", 80, (40, 160, 60)),
        ("C", 50, (40, 90, 220)),
        ("D", 90, (230, 140, 20)),
    ]
    for i, (lbl, val, col) in enumerate(bars):
        bx0 = x_left + 18 + i * 58
        bx1 = bx0 + 34
        by0 = int(y_bot - val * 1.8)
        c.rect(bx0, by0, bx1, y_bot - 1, col)
        c.text(bx0 + 11, y_bot + 10, lbl, (20, 20, 20), scale=2)
    return c.to_png_b64()


def img_shape_grid_4x4():
    RED, BLUE, GREEN = (220, 35, 35), (30, 80, 225), (30, 175, 55)
    grid = [
        [("tri", BLUE),  ("sq", BLUE),   ("tri", RED),   ("cir", BLUE)],
        [("cir", GREEN), ("tri", GREEN), ("sq", RED),    ("tri", BLUE)],
        [("tri", RED),   ("cir", BLUE),  ("tri", BLUE),  ("sq", GREEN)],
        [("sq", BLUE),   ("tri", GREEN), ("cir", RED),   ("sq", BLUE)],
    ]
    c = Canvas(256, 256, (255, 255, 255))
    for r in range(4):
        for col in range(4):
            cx, cy = 32 + col * 64, 32 + r * 64
            shape, color = grid[r][col]
            if shape == "sq":
                c.rect(cx - 18, cy - 18, cx + 18, cy + 18, color)
            elif shape == "cir":
                c.circle(cx, cy, 19, color)
            else:
                c.triangle((cx, cy - 20), (cx - 20, cy + 18), (cx + 20, cy + 18), color)
    return c.to_png_b64()


def img_ocr_invoice():
    c = Canvas(320, 180, (255, 255, 255))
    c.rect(10, 10, 310, 170, (248, 248, 248))
    c.line(10, 10, 310, 10, (40, 40, 40), 2)
    c.line(10, 170, 310, 170, (40, 40, 40), 2)
    c.line(10, 10, 10, 170, (40, 40, 40), 2)
    c.line(310, 10, 310, 170, (40, 40, 40), 2)
    c.text(24, 32,  "ITEM A: 147", (15, 15, 15), scale=3)
    c.text(24, 78,  "ITEM B: 285", (15, 15, 15), scale=3)
    c.text(24, 124, "DISC  : -64", (180, 20, 20), scale=3)
    return c.to_png_b64()


def img_coord_triangle():
    c = Canvas(288, 288, (255, 255, 255))
    ox, oy, step = 36, 252, 28

    def to_px(gx, gy):
        return (ox + gx * step, oy - gy * step)

    c.triangle(to_px(1, 1), to_px(7, 2), to_px(3, 7), (100, 165, 245))
    for i in range(9):
        x = ox + i * step
        y = oy - i * step
        c.line(x, oy, x, oy - 8 * step, (170, 170, 170), 1)
        c.line(ox, y, ox + 8 * step, y, (170, 170, 170), 1)
        c.text(x - 4, oy + 8, str(i), (20, 20, 20), scale=2)
        c.text(ox - 22, y - 6, str(i), (20, 20, 20), scale=2)
    c.line(ox, oy, ox + 8 * step, oy, (20, 20, 20), 2)
    c.line(ox, oy, ox, oy - 8 * step, (20, 20, 20), 2)
    for vx, vy in [(1, 1), (7, 2), (3, 7)]:
        px, py = to_px(vx, vy)
        c.circle(px, py, 5, (210, 30, 30))
    return c.to_png_b64()


# ==============================================================================
# 4. Streaming Inference Client & Strict Graders
# ==============================================================================
def call_llm(prompt, stream_title="", image_b64=None, max_tokens=16384):
    if image_b64:
        user_content = [
            {"type": "text", "text": prompt},
            {"type": "image_url", "image_url": {"url": image_b64}},
        ]
    else:
        user_content = prompt

    body = {
        "model": MODEL_ID,
        "messages": [
            {"role": "system", "content": "Solve rigorously but keep your internal reasoning concise. Verify all edge cases before emitting the exact final answer. Do not include self-test code or top-level assertions in Python outputs."},
            {"role": "user", "content": user_content},
        ],
        "max_tokens": max_tokens,
        "temperature": 0.6,
        "top_p": 0.95,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    if IS_LLAMACPP:
        body["top_k"] = 20
        body["min_p"] = 0.0
        body["cache_prompt"] = False

    req = urllib.request.Request(
        f"{API_BASE_URL}/chat/completions",
        data=json.dumps(body).encode("utf-8"),
        headers=auth_headers(),
    )

    box = StreamBox(stream_title)
    box.render()

    content_parts = []
    timings = {}
    usage = {}
    in_reasoning = False
    live_tokens = 0
    t0 = time.time()

    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            for raw_line in r:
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
                    timings = chunk["timings"]
                if chunk.get("usage"):
                    usage = chunk["usage"]

                choices = chunk.get("choices") or []
                if not choices:
                    continue
                delta = choices[0].get("delta") or {}

                r_tok = delta.get("reasoning_content")
                c_tok = delta.get("content")
                tok_inc = 1 if (r_tok or c_tok) else 0
                live_tokens += tok_inc

                if r_tok:
                    if not in_reasoning:
                        in_reasoning = True
                        box.feed("[Think] ")
                    box.feed(r_tok, add_tokens=tok_inc)
                    tok_inc = 0

                if c_tok:
                    if in_reasoning:
                        in_reasoning = False
                        box.feed("\n[Answer] ")
                    content_parts.append(c_tok)
                    box.feed(c_tok, add_tokens=tok_inc)
    finally:
        box.close()

    elapsed = time.time() - t0
    prompt_tokens = int(timings.get("prompt_n") or usage.get("prompt_tokens") or 0)
    gen_tokens = int(timings.get("predicted_n") or usage.get("completion_tokens") or live_tokens)
    if not timings.get("predicted_per_second") and gen_tokens > 0 and elapsed > 0:
        timings["predicted_per_second"] = gen_tokens / elapsed

    token_info = {
        "prompt_tokens": prompt_tokens,
        "gen_tokens": gen_tokens,
        "total_tokens": prompt_tokens + gen_tokens,
    }

    content = "".join(content_parts)
    clean = re.sub(r"<(?:think|thought|thinking)>.*?</(?:think|thought|thinking)>", "", content, flags=re.S).strip()
    if "</think>" in clean:
        clean = clean.split("</think>")[-1].strip()
    return clean, timings, token_info, elapsed


def extract_code_block(text):
    blocks = re.findall(r"```(?:[a-zA-Z0-9_+-]+)?\s*\n(.*?)```", text, re.S)
    return blocks[-1] if blocks else text


def strip_comments_and_docstrings(src):
    try:
        tree = ast.parse(src)
        for node in ast.walk(tree):
            if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
                if (node.body and isinstance(node.body[0], ast.Expr)
                        and isinstance(node.body[0].value, ast.Constant)
                        and isinstance(node.body[0].value.value, str)):
                    node.body[0] = ast.Pass()
        return ast.unparse(tree)
    except Exception:
        return src


def grade_python_exec(code_text, test_harness, forbidden_regex=None):
    code = extract_code_block(code_text).strip()
    if not code:
        return False, "No code block or content extracted"
    if forbidden_regex and re.search(forbidden_regex, strip_comments_and_docstrings(code)):
        return False, f"Forbidden pattern matched: {forbidden_regex}"
    full = "from typing import List, Dict, Optional, Tuple, Any\n" + code + "\n" + test_harness
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as tf:
        tf.write(full)
        tf_path = tf.name
    try:
        p = subprocess.run([sys.executable, tf_path], capture_output=True, text=True, timeout=12)
        if p.returncode == 0:
            return True, ""
        err = (p.stderr or p.stdout or "").strip().splitlines()
        detail = " | ".join(line.strip() for line in err[-2:])
        return False, detail if detail else f"Python exited with code {p.returncode}"
    except subprocess.TimeoutExpired:
        return False, "Python execution timed out (12s)"
    except Exception as e:
        return False, f"Python harness error: {e}"
    finally:
        try:
            os.remove(tf_path)
        except OSError:
            pass


def grade_awk_exec(ans, log_data, expected_stdout):
    raw = extract_code_block(ans).strip()
    if not raw:
        return False, "Empty awk output"
    m = re.search(r"awk\s+(?:-[^\s]+\s+)*'([^']+)'", raw, re.S)
    prog = m.group(1) if m else raw
    if re.search(r"\b(system|getline)\b|(?<!\|)\|(?!\|)", prog):
        return False, f"Disallowed awk construct in program: {prog[:120]}"
    with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as tf:
        tf.write(log_data)
        log_path = tf.name
    try:
        p = subprocess.run(["awk", prog, log_path], capture_output=True, text=True, timeout=5)
        if p.returncode != 0:
            err = (p.stderr or "").strip().splitlines()
            return False, f"awk exit {p.returncode}: {err[-1] if err else 'unknown error'}"
        got = p.stdout.strip()
        if got != expected_stdout:
            return False, f"Expected {expected_stdout!r}, got {got!r}"
        return True, ""
    except subprocess.TimeoutExpired:
        return False, "awk execution timed out (5s)"
    except Exception as e:
        return False, f"awk harness error: {e}"
    finally:
        try:
            os.remove(log_path)
        except OSError:
            pass


def grade_json_check(ans, fn):
    raw = extract_code_block(ans).strip()
    m = re.search(r"(\{.*\}|\[.*\])", raw, re.S)
    if not m:
        return False, "No JSON object or array found in output"
    try:
        parsed = json.loads(m.group(1))
    except Exception as e:
        return False, f"Invalid JSON: {e}"
    try:
        if bool(fn(parsed)):
            return True, ""
        return False, f"JSON schema/value mismatch: {json.dumps(parsed, ensure_ascii=False)[:140]}"
    except Exception as e:
        return False, f"JSON validator error: {e}"


def grade_answer_token(ans, expected, aliases=None):
    targets = [expected] + (aliases or [])
    for t in targets:
        esc = re.escape(t)
        if re.search(rf"(?:ANSWER\s*:\s*|\\boxed\{{|\*\*)\s*{esc}(?:\}}|[\s\*\.\,\)]|$)", ans, re.I):
            return True, ""
    last_lines = [ln.strip() for ln in ans.splitlines() if ln.strip()][-3:]
    for ln in last_lines:
        for t in targets:
            esc = re.escape(t)
            if re.search(rf"(?:^|[\s\*\{{]){esc}(?:$|[\s\*\.\}}])", ln, re.I):
                return True, ""
    tail = " / ".join(last_lines) if last_lines else "(empty)"
    return False, f"Expected {expected!r}; last lines: {tail[:140]}"


# ==============================================================================
# 5. Qwen4-35B-A3B Full 30-Benchmark Matrix (5 Categories)
# ==============================================================================
CATEGORIES = [
    (1, "Coding Agent",         "C"),
    (2, "General & Tool Agent", "D"),
    (3, "Knowledge & Arch",     "E"),
    (4, "STEM & Reasoning",     "F"),
    (5, "Multimodal Vision",    "G"),
]

QUICK_TEST_IDS = {1, 9, 15, 19, 25}

BENCHMARKS = [
    # ==================== Category 1: Coding Agent [1-8] ====================
    {
        "id": 1, "cat_id": 1, "bench": "SWE-bench Pro", "desc": "RangeModule half-open [l,r)",
        "q4_ref": "82.4",
        "prompt": (
            "Implement Python class `RangeModule` tracking half-open intervals `[left, right)` with:\n"
            "- `add_range(left: int, right: int) -> None`\n"
            "- `remove_range(left: int, right: int) -> None`\n"
            "- `query_range(left: int, right: int) -> bool` (True iff EVERY real number in `[left, right)` is tracked).\n"
            "Handle adjacent merges, partial splits, empty ranges, and 5000 ops efficiently. Output ONLY ```python ... ```."
        ),
        "hint": (
            "Store intervals as a sorted list of `(start, end)` tuples (avoid flat alternating lists to prevent index-parity bugs). "
            "In `add_range(left, right)`, merge all intervals overlapping or touching `[left, right)` (`iv_end >= left and iv_start <= right`, so `[10,14)` and `[14,16)` merge). "
            "In `query_range(left, right)`, binary-search the rightmost interval with `start <= left` and verify `iv_start <= left and right <= iv_end`. "
            "Output ONLY the `RangeModule` class with NO test code or `assert` statements."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "rm = RangeModule()\n"
            "rm.add_range(10, 20); rm.remove_range(14, 16)\n"
            "assert rm.query_range(10, 14) is True\n"
            "assert rm.query_range(13, 15) is False\n"
            "assert rm.query_range(16, 17) is True\n"
            "rm.add_range(14, 16); assert rm.query_range(10, 20) is True\n"
            "rm.add_range(20, 30); rm.remove_range(12, 25)\n"
            "assert rm.query_range(10, 12) is True and rm.query_range(25, 30) is True\n"
            "assert rm.query_range(11, 13) is False and rm.query_range(24, 26) is False\n"
            "rm.remove_range(0, 100); assert rm.query_range(10, 11) is False\n"
        ),
    },
    {
        "id": 2, "cat_id": 1, "bench": "DeepSWE v1.1", "desc": "Strict O(1) LFU Cache",
        "q4_ref": "59.1",
        "prompt": (
            "Implement Python class `LFUCache(capacity: int)` with strict O(1) `get(key: int) -> int` (-1 if absent) "
            "and `put(key: int, value: int) -> None`. Tie-break least-frequently-used evictions by least-recently-used. "
            "Must handle `capacity == 0` and updating existing keys. Output ONLY ```python ... ```."
        ),
        "hint": "Use `defaultdict(OrderedDict)` for frequency buckets, and always increment `min_freq` when the `min_freq` bucket becomes empty.",
        "grader": lambda ans: grade_python_exec(
            ans,
            "c0 = LFUCache(0); c0.put(1,1); assert c0.get(1) == -1\n"
            "c = LFUCache(2)\n"
            "c.put(1,1); c.put(2,2); assert c.get(1)==1\n"
            "c.put(3,3); assert c.get(2)==-1 and c.get(3)==3\n"
            "c.put(4,4); assert c.get(1)==-1 and c.get(3)==3 and c.get(4)==4\n"
            "c.put(4,40); assert c.get(4)==40\n"
            "c.put(5,5); assert c.get(3)==-1 and c.get(5)==5 and c.get(4)==40\n"
        ),
    },
    {
        "id": 3, "cat_id": 1, "bench": "Terminal-Bench 2.1", "desc": "POSIX awk 5xx latency agg",
        "q4_ref": "84.8",
        "prompt": (
            "Write a portable POSIX `awk` one-liner (no gawk-only extensions, no `system`/`getline`/pipes) that reads "
            "whitespace-separated log lines `<ts> <endpoint> <status> <latency_ms>`, ignores malformed lines with NF<4 "
            "and non-5xx statuses, and prints ONLY the single endpoint with the HIGHEST average latency among HTTP 500-599 "
            "responses formatted as `<endpoint> <avg>` rounded to 1 decimal place (e.g. `/api/x 245.5`). Output ONLY the awk command."
        ),
        "grader": lambda ans: grade_awk_exec(
            ans,
            "100 /health 200 10\n"
            "101 /v1/chat 500 300\n"
            "102 /v1/chat 503 500\n"
            "103 /v1/embed 502 450\n"
            "104 /v1/embed 200 9999\n"
            "105 /v1/chat 500 400\n"
            "MALFORMED_LINE\n"
            "106 /v1/embed 504 460\n",
            "/v1/embed 455.0",
        ),
    },
    {
        "id": 4, "cat_id": 1, "bench": "SWE-bench Multiling", "desc": "RFC 3629 UTF-8 byte validator",
        "q4_ref": "74.5",
        "prompt": (
            "Write Python `is_valid_utf8(data: bytes) -> bool` strictly implementing RFC 3629 UTF-8 byte validation "
            "FROM SCRATCH without calling `.decode()`, `codecs`, or `str(..., encoding)`. Must reject overlong encodings "
            "(e.g. `C0 AF`, `E0 80 AF`, `F0 80 80 AF`), UTF-16 surrogates (`U+D800..U+DFFF`), codepoints `> U+10FFFF`, "
            "and truncated sequences. Output ONLY ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert is_valid_utf8(b'Hello') is True\n"
            "assert is_valid_utf8('中文🚀'.encode('utf-8')) is True\n"
            "assert is_valid_utf8(b'\\xc0\\xaf') is False\n"
            "assert is_valid_utf8(b'\\xe0\\x80\\xaf') is False\n"
            "assert is_valid_utf8(b'\\xed\\xa0\\x80') is False\n"
            "assert is_valid_utf8(b'\\xed\\xbf\\xbf') is False\n"
            "assert is_valid_utf8(b'\\xf0\\x80\\x80\\xaf') is False\n"
            "assert is_valid_utf8(b'\\xf4\\x90\\x80\\x80') is False\n"
            "assert is_valid_utf8(b'\\xf4\\x8f\\xbf\\xbf') is True\n"
            "assert is_valid_utf8(b'\\xe2\\x82') is False\n",
            forbidden_regex=r"\.decode\s*\(|\bcodecs\b|str\s*\([^)]*encoding",
        ),
    },
    {
        "id": 5, "cat_id": 1, "bench": "FrontierCode-AA", "desc": "Bitmask BFS Keys & Locks",
        "q4_ref": "53.2",
        "prompt": (
            "Write Python `shortest_path_all_keys(grid: list[str]) -> int`. In the 2D grid: `.` empty, `#` wall, `@` start, "
            "`a`-`f` keys, `A`-`F` locks (passable only with matching key). Return minimum 4-directional steps to collect "
            "ALL keys, or `-1` if impossible. Output ONLY ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert shortest_path_all_keys(['@.a..','###.#','b.A.B']) == 8\n"
            "assert shortest_path_all_keys(['@..aA','..B#.','....b']) == 6\n"
            "assert shortest_path_all_keys(['@Aa']) == -1\n"
        ),
    },
    {
        "id": 6, "cat_id": 1, "bench": "Claw-Eval (Avg)", "desc": "From-scratch JSON parser",
        "q4_ref": "76.0",
        "prompt": (
            "Write a recursive-descent Python function `parse_json(s: str)` FROM SCRATCH (NO `import json`, `eval`, `ast`). "
            "Must parse nested dicts, lists, strings with `\\\"`, `\\\\`, `\\n`, `\\uXXXX` escapes, ints, negative/scientific floats, "
            "`true`, `false`, `null`, and raise `ValueError` on trailing commas, leading zeros (`01`), or trailing garbage. "
            "Output ONLY ```python ... ```."
        ),
        "hint": "Use a simple index-pointer recursive descent parser class. Keep reasoning brief and output the complete Python function directly.",
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert parse_json(r'{\"a\":[1,-2.5e2,true,false,null,\"x\\n\\u0041\"]}') == {'a':[1,-250.0,True,False,None,'x\\nA']}\n"
            "for bad in ['[1,2,]', '01', '{\"a\":1} extra', '\"unterminated']:\n"
            "  try:\n    parse_json(bad); assert False\n"
            "  except ValueError:\n    pass\n",
            forbidden_regex=r"\b(import\s+json|from\s+json|eval\s*\(|literal_eval)\b",
        ),
    },
    {
        "id": 7, "cat_id": 1, "bench": "QwenClawBench", "desc": "5-field Cron next-run calc",
        "q4_ref": "64.0",
        "prompt": (
            "Write Python `next_cron(expr: str, start: tuple[int,int,int,int,int]) -> tuple[int,int,int,int,int]` "
            "taking standard 5-field cron `min hour dom month dow` (`0=Sun..6=Sat`, supporting `*`, `*/s`, `a-b`, `a-b/s`, commas) "
            "and `start=(year,month,day,hour,minute)`. Return the earliest matching tuple STRICTLY AFTER `start`. "
            "Handle leap years (2024 leap, 2100 non-leap) and standard cron OR semantics when both dom and dow are restricted. "
            "Output ONLY ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert next_cron('*/15 0 29 2 *', (2024, 2, 29, 0, 45)) == (2028, 2, 29, 0, 0)\n"
            "assert next_cron('0 0 29 2 *', (2096, 3, 1, 0, 0)) == (2104, 2, 29, 0, 0)\n"
            "assert next_cron('30 9 * * 1-5', (2026, 12, 12, 10, 0)) == (2026, 12, 14, 9, 30)\n"
        ),
    },
    {
        "id": 8, "cat_id": 1, "bench": "NL2Repo", "desc": "O(log n) RangeBIT add/sum",
        "q4_ref": "41.2",
        "prompt": (
            "Implement Python class `RangeBIT(n: int)` (0-indexed array of length `n` initialized to 0) supporting:\n"
            "- `range_add(l: int, r: int, val: int) -> None` (inclusive `[l, r]`)\n"
            "- `range_sum(l: int, r: int) -> int` (inclusive `[l, r]`)\n"
            "Both operations MUST run in O(log n) time (tested up to n=100000 with 20000 ops). Output ONLY ```python ... ```."
        ),
        "hint": "Use two 1-indexed Fenwick trees of size n + 2 (or guard i <= n) to avoid IndexError when updating r + 2.",
        "grader": lambda ans: grade_python_exec(
            ans,
            "bit = RangeBIT(100000)\n"
            "bit.range_add(0, 99999, 3)\n"
            "bit.range_add(10, 50000, -2)\n"
            "assert bit.range_sum(0, 9) == 30\n"
            "assert bit.range_sum(10, 19) == 10\n"
            "assert bit.range_sum(0, 99999) == 300000 - 2 * 49991\n"
            "for i in range(5000): bit.range_add(i, i + 1000, 1)\n"
            "assert bit.range_sum(1000, 1000) == 1001 + 1\n"
        ),
    },

    # ==================== Category 2: General & Tool Agent [9-14] ====================
    {
        "id": 9, "cat_id": 2, "bench": "Tau2-Bench", "desc": "Multi-policy K8s triage plan",
        "q4_ref": "82.3",
        "prompt": (
            "Policies:\n"
            "1. Never `delete_pvc` while any pod mounts it (scale deployment to 0 first).\n"
            "2. Never `scale_deploy` to 0 if `pdb_min_available > 0` without first running `patch_pdb(min=0)`.\n"
            "3. Never `patch_pdb` unless `maintenance_mode` is enabled via `set_maintenance(true)`.\n"
            "Current state: `maintenance_mode=false`, `pdb_min_available=1`, `replicas=2`, PVC `db-pvc` must be deleted.\n"
            "Output ONLY JSON listing the EXACT 4-step ordered tool sequence: "
            "{\"steps\": [\"tool1\", \"tool2\", \"tool3\", \"tool4\"]} using names from: "
            "`set_maintenance`, `patch_pdb`, `scale_deploy`, `delete_pvc`."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: d.get("steps") == ["set_maintenance", "patch_pdb", "scale_deploy", "delete_pvc"]
        ),
    },
    {
        "id": 10, "cat_id": 2, "bench": "VITA-Bench", "desc": "Deadlock & cycle root-cause",
        "q4_ref": "48.0",
        "prompt": (
            "Service startup dependencies:\n"
            "- `gateway` requires `auth` and `litellm`\n"
            "- `litellm` requires `valkey` and `llamacpp`\n"
            "- `auth` requires `postgres`\n"
            "- `postgres` requires `vault`\n"
            "- `vault` requires `auth` (misconfiguration!)\n"
            "Identify the exact cyclic nodes (sorted alphabetically) and the non-cyclic services that CAN start immediately "
            "with zero dependencies among `{gateway, auth, litellm, valkey, llamacpp, postgres, vault}`.\n"
            "Output ONLY JSON: {\"cycle\": [...], \"ready_immediately\": [...] } (both arrays sorted alphabetically)."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: d.get("cycle") == ["auth", "postgres", "vault"]
            and d.get("ready_immediately") == ["llamacpp", "valkey"]
        ),
    },
    {
        "id": 11, "cat_id": 2, "bench": "DeepPlanning", "desc": "4-Core RCPSP makespan",
        "q4_ref": "39.5",
        "prompt": (
            "Resource-Constrained Scheduling (RCPSP) with a HARD cluster limit of 4 CPU cores total (no preemption):\n"
            "- Task A: 3h, 2 cores, deps=[]\n"
            "- Task B: 4h, 2 cores, deps=[]\n"
            "- Task C: 2h, 3 cores, deps=[A]\n"
            "- Task D: 5h, 2 cores, deps=[A]\n"
            "- Task E: 3h, 2 cores, deps=[B]\n"
            "- Task F: 2h, 3 cores, deps=[C, D, E]\n"
            "What is the EXACT minimum total hours (makespan) to finish all 6 tasks? End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "12"),
    },
    {
        "id": 12, "cat_id": 2, "bench": "MCPMark", "desc": "JSON-RPC 2.0 MCP batch",
        "q4_ref": "51.0",
        "prompt": (
            "Tools available: `kv_get(key)` [active], `kv_set(key, ttl_sec)` [active], `kv_put(key)` [DEPRECATED - do not use].\n"
            "Construct a valid JSON-RPC 2.0 BATCH (JSON array of 2 MCP `tools/call` objects):\n"
            "1. `id: 101`: call active read tool for key `session:42`.\n"
            "2. `id: 102`: call active write tool for key `session:42` with integer `ttl_sec: 300`.\n"
            "Output ONLY the JSON array."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda arr: isinstance(arr, list) and len(arr) == 2
            and arr[0].get("jsonrpc") == "2.0" and arr[0].get("id") == 101 and arr[0].get("method") == "tools/call"
            and arr[0].get("params", {}).get("name") == "kv_get"
            and arr[0].get("params", {}).get("arguments", {}).get("key") == "session:42"
            and arr[1].get("jsonrpc") == "2.0" and arr[1].get("id") == 102 and arr[1].get("method") == "tools/call"
            and arr[1].get("params", {}).get("name") == "kv_set"
            and arr[1].get("params", {}).get("arguments", {}).get("key") == "session:42"
            and arr[1].get("params", {}).get("arguments", {}).get("ttl_sec") == 300
        ),
    },
    {
        "id": 13, "cat_id": 2, "bench": "APEX-Agents v1.1", "desc": "Multi-hop K8s config audit",
        "q4_ref": "68.5",
        "prompt": (
            "Audit these 4 snippets and identify ALL failing defect codes from `{PORT_MISMATCH, SECRET_KEY_MISMATCH, CACHE_TYPE_UNSUPPORTED, NETPOL_DENY}`:\n"
            "[1] llamacpp-rocm-svc exposes port `8080`, targetPort `8080`.\n"
            "[2] LiteLLM config points `api_base: http://llamacpp-rocm-svc.llamacpp-rocm.svc:8081/v1`.\n"
            "[3] Secret `llamacpp-api-key` stores key `api-key`, while Deployment env reads `secretKeyRef.key: api_key`.\n"
            "[4] NetworkPolicy on `litellm` allows egress TCP `6379` and `8080`, denying all other egress.\n"
            "Output ONLY JSON: {\"defects\": [...]} (sorted alphabetically)."
        ),
        "hint": "Include both root-cause misconfigurations AND any secondary runtime blocks triggered by them (e.g., if a misconfigured port causes NetworkPolicy to deny traffic).",
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: d.get("defects") == ["NETPOL_DENY", "PORT_MISMATCH", "SECRET_KEY_MISMATCH"]
        ),
    },
    {
        "id": 14, "cat_id": 2, "bench": "WideSearch", "desc": "Temporal override & unit trap",
        "q4_ref": "66.2",
        "prompt": (
            "Reconcile the LATEST valid configuration from these logs (later timestamps override earlier ones):\n"
            "[2026-01-05] Initial spec: ctx=65536, draft_max=5, timeout=2.5 minutes.\n"
            "[2026-02-10] Patch A: doubled ctx to 131072, reduced draft_max by 2.\n"
            "[2026-03-01] Patch B: increased timeout by 150 seconds.\n"
            "[2026-03-02] Rollback note: Patch B was NOT rolled back; only a failed draft_max=8 experiment was reverted to Patch A.\n"
            "Output ONLY JSON: {\"ctx\": int, \"draft_max\": int, \"timeout_sec\": int}."
        ),
        "grader": lambda ans: grade_json_check(
            ans,
            lambda d: d.get("ctx") == 131072 and d.get("draft_max") == 3 and d.get("timeout_sec") == 300
        ),
    },

    # ==================== Category 3: Knowledge & Arch [15-18] ====================
    {
        "id": 15, "cat_id": 3, "bench": "MMLU-Pro", "desc": "Exact GQA KV Cache MiB math",
        "q4_ref": "87.5",
        "prompt": (
            "Calculate the exact KV Cache memory in MiB (1 MiB = 1024^2 bytes) for a single sequence of length 131,072 tokens "
            "on a 48-layer Transformer using GQA with `n_kv_heads = 4`, `head_dim = 128`, storing both K and V in FP16 (2 bytes/element). "
            "End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "12288"),
    },
    {
        "id": 16, "cat_id": 3, "bench": "MMLU-Redux", "desc": "Raft Fig. 8 commit safety",
        "q4_ref": "94.1",
        "prompt": (
            "In Ongaro & Ousterhout's Raft paper (Figure 8 safety corner case), why is a new leader FORBIDDEN from directly "
            "committing a log entry from a PREVIOUS term merely because it is stored on a majority of servers?\n"
            "A) Because Raft followers reject AppendEntries containing older term numbers\n"
            "B) Because a future leader with a higher term could still overwrite that majority-replicated old-term entry; "
            "the leader must only commit by counting replicas for entries from its CURRENT term (committing prior entries indirectly)\n"
            "C) Because old-term entries cannot be persisted to WAL until a snapshot completes\n"
            "D) Because Raft requires unanimous agreement (all N nodes) to commit entries from earlier terms\n"
            "Reply ONLY with `ANSWER: <letter>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "B"),
    },
    {
        "id": 17, "cat_id": 3, "bench": "SuperGPQA", "desc": "Reduced density matrix purity",
        "q4_ref": "68.4",
        "prompt": (
            "Consider the normalized two-qubit pure state `|psi> = (1/sqrt(10)) * (|00> + 2|01> + 2|10> + |11>)`. "
            "Let `rho_A = Tr_B(|psi><psi|)` be the reduced density matrix of subsystem A. "
            "Compute the exact purity `Tr(rho_A^2)` as a reduced fraction `p/q`. End with `ANSWER: <p/q>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "41/50", aliases=["0.82", r"\frac{41}{50}"]),
    },
    {
        "id": 18, "cat_id": 3, "bench": "Qwen4-Arch QA", "desc": "MTP expected tokens/step",
        "q4_ref": "91.5",
        "prompt": (
            "In MTP speculative decoding with `K = 3` draft tokens (`spec-draft-n-max = 3`), independent token acceptance "
            "probability `alpha = 0.6`, and 1 bonus token sampled whenever all K draft tokens are accepted (standard "
            "Leviathan et al. expectation `(1 - alpha^(K+1)) / (1 - alpha)`), compute the EXACT expected tokens emitted "
            "per verification step as a decimal. End with `ANSWER: <decimal>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "2.176", aliases=["272/125"]),
    },

    # ==================== Category 4: STEM & Reasoning [19-24] ====================
    {
        "id": 19, "cat_id": 4, "bench": "GPQA-Diamond", "desc": "Relativistic inelastic mass",
        "q4_ref": "87.0",
        "prompt": (
            "A relativistic particle of rest mass `m` with kinetic energy `3*m*c^2` collides head-on with a stationary "
            "particle of rest mass `2*m` and sticks to it, forming a single composite particle of rest mass `M`. "
            "Compute the exact integer value of `M^2 / m^2`. End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "21"),
    },
    {
        "id": 20, "cat_id": 4, "bench": "HLE", "desc": "Wheel W_6 chromatic poly",
        "q4_ref": "28.5",
        "prompt": (
            "Let `W_6` be the 6-vertex wheel graph consisting of a single central hub vertex adjacent to all 5 vertices "
            "of a 5-cycle `C_5`. How many proper vertex colorings of `W_6` exist using at most `k = 4` labeled colors? "
            "End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "120"),
    },
    {
        "id": 21, "cat_id": 4, "bench": "LiveCodeBench v6", "desc": "Digit DP up to 10^12",
        "q4_ref": "84.2",
        "prompt": (
            "Write Python `count_valid_numbers(L: int, R: int, m: int) -> int` returning the count of integers `x` in `[L, R]` "
            "(1 <= L <= R <= 10^15, 1 <= m <= 50) whose base-10 representation has NO two adjacent identical digits AND "
            "whose sum of digits is divisible by `m`. Must use Digit DP (O(log R * 10 * m)). Output ONLY ```python ... ```."
        ),
        "grader": lambda ans: grade_python_exec(
            ans,
            "assert count_valid_numbers(10, 500, 7) == 56\n"
            "assert count_valid_numbers(1, 9999, 11) == 670\n"
            "assert count_valid_numbers(1000000, 1000000000000, 13) == 24441170654\n"
        ),
    },
    {
        "id": 22, "cat_id": 4, "bench": "HMMT Feb 26", "desc": "Power tower 7^(7^7) mod 1000",
        "q4_ref": "88.0",
        "prompt": (
            "Find the last three digits of `7^(7^7)` (i.e. `7^(7^7) mod 1000`). End with `ANSWER: <3-digit integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "343"),
    },
    {
        "id": 23, "cat_id": 4, "bench": "IMOAnswerBench", "desc": "Deg-2026 Lagrange poly eval",
        "q4_ref": "83.4",
        "prompt": (
            "Let `P(x)` be a polynomial of degree 2026 such that `P(k) = k / (k + 1)` for all integers `k = 0, 1, 2, ..., 2026`. "
            "Compute the exact integer value of `2028 * P(2027)`. End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "2026"),
    },
    {
        "id": 24, "cat_id": 4, "bench": "AIME26", "desc": "3-variable LCM triple count",
        "q4_ref": "94.5",
        "prompt": (
            "Find the number of ordered triples `(a, b, c)` of positive integers satisfying:\n"
            "- `lcm(a, b) = 2^3 * 3^2 * 5^1`\n"
            "- `lcm(b, c) = 2^2 * 3^3 * 5^2`\n"
            "- `lcm(c, a) = 2^3 * 3^3 * 5^2`\n"
            "End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "75"),
    },

    # ==================== Category 5: Multimodal Vision [25-30] ====================
    {
        "id": 25, "cat_id": 5, "bench": "RealWorldQA", "desc": "Vision analog clock 04:40",
        "q4_ref": "82.9",
        "image_fn": img_analog_clock_0440,
        "prompt": (
            "Read the analog clock carefully (short thick black hand = hour, long red hand = minute). "
            "What exact time is shown in `HH:MM` 12-hour format (e.g. `03:15`)? Reply ONLY with `ANSWER: <HH:MM>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "04:40", aliases=["4:40"]),
    },
    {
        "id": 26, "cat_id": 5, "bench": "ERQA", "desc": "Vision 5x5 maze BFS steps",
        "q4_ref": "67.2",
        "image_fn": img_maze_5x5,
        "prompt": (
            "This 5x5 grid maze has a GREEN start cell (top-left), a RED goal cell (bottom-right), WHITE open cells, "
            "and BLACK walls. Moving only orthogonally (up/down/left/right) by 1 cell per step, what is the EXACT "
            "minimum number of steps from GREEN to RED? End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "12"),
    },
    {
        "id": 27, "cat_id": 5, "bench": "ChartoGraphy", "desc": "Vision chart top2-bot2 diff",
        "q4_ref": "85.4",
        "image_fn": img_chart_arithmetic,
        "prompt": (
            "Read the exact values of all four bars (A, B, C, D) from the y-axis gridlines. "
            "Compute `(sum of the 2 TALLEST bars) - (sum of the 2 SHORTEST bars)`. End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "90"),
    },
    {
        "id": 28, "cat_id": 5, "bench": "MMMU-Pro Vision", "desc": "Vision conjunction counting",
        "q4_ref": "74.0",
        "image_fn": img_shape_grid_4x4,
        "prompt": (
            "Inspect all 16 shapes in this 4x4 grid. Count ONLY the shapes that are BOTH **BLUE** AND **TRIANGLES** "
            "(ignore blue squares, blue circles, red triangles, and green triangles). End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "3"),
    },
    {
        "id": 29, "cat_id": 5, "bench": "DocVQA-Visual", "desc": "Vision bitmap OCR receipt",
        "q4_ref": "93.2",
        "image_fn": img_ocr_invoice,
        "prompt": (
            "Read the three signed numbers shown on this receipt (`ITEM A`, `ITEM B`, and negative `DISC`) "
            "and compute the exact net total (`ITEM A + ITEM B + DISC`). End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "368"),
    },
    {
        "id": 30, "cat_id": 5, "bench": "MathVista-Visual", "desc": "Vision grid triangle area",
        "q4_ref": "81.6",
        "image_fn": img_coord_triangle,
        "prompt": (
            "Read the exact `(x, y)` coordinates of the 3 red vertices of the shaded blue triangle on this 0..8 grid "
            "and compute its exact area. End with `ANSWER: <integer>`."
        ),
        "grader": lambda ans: grade_answer_token(ans, "17", aliases=["17.0"]),
    },
]


# ==============================================================================
# 6. Runner & Strictly Aligned 2-Column Menu (Fixed Width = 120)
# ==============================================================================
def avg_ref(vals):
    nums = [float(x) for x in vals if x != "-"]
    return f"{sum(nums)/len(nums):.1f}%" if nums else "-"


def run_suite(selected_cases, label):
    print(f"\n[RUN] {label} ({len(selected_cases)} tests) -> {MODEL_ID} @ {API_BASE_URL}")
    print("-" * WIDTH)

    cat_map = {cid: cname for cid, cname, _ in CATEGORIES}
    cat_stats = {}
    tps_list, ttft_list, mtp_acc = [], [], []
    tot_prompt_tok = 0
    tot_gen_tok = 0

    for case in selected_cases:
        cname = cat_map[case["cat_id"]]
        st = cat_stats.setdefault(cname, {"pass": 0, "total": 0, "q4": [], "gen_tok": 0})
        st["total"] += 1
        st["q4"].append(case["q4_ref"])
        id_str = f"[{case['id']}]"

        try:
            img_b64 = case["image_fn"]() if "image_fn" in case else None
            tag = "VISION" if img_b64 else "TEXT"
            stream_title = f"{id_str} [{tag}] {case['bench']} - {case['desc']}"

            def eval_ans(output_text):
                try:
                    res = case["grader"](output_text)
                    if isinstance(res, tuple):
                        return bool(res[0]), str(res[1] or "")
                    return bool(res), ("" if res else "Grader returned False")
                except Exception as e:
                    return False, f"Grader exception: {e}"

            ans, timings, tok_info, _ = call_llm(case["prompt"], stream_title=stream_title, image_b64=img_b64)
            ok, detail = eval_ans(ans)
            retried = False

            if not ok:
                retried = True
                hint_text = case.get("hint") or f"Previous attempt failed ({detail}). Carefully fix the issue and verify edge cases."
                retry_prompt = f"{case['prompt']}\n\nHint: {hint_text}"
                ans, timings, tok_info2, _ = call_llm(
                    retry_prompt,
                    stream_title=f"{stream_title} [RETRY+HINT]",
                    image_b64=img_b64,
                )
                ok, detail = eval_ans(ans)
                tok_info["gen_tokens"] += tok_info2["gen_tokens"]
                tok_info["prompt_tokens"] += tok_info2["prompt_tokens"]

            if ok:
                st["pass"] += 1

            gen_tok = tok_info["gen_tokens"]
            prompt_tok = tok_info["prompt_tokens"]
            st["gen_tok"] += gen_tok
            tot_gen_tok += gen_tok
            tot_prompt_tok += prompt_tok

            pps = timings.get("predicted_per_second", 0.0)
            pm = timings.get("prompt_ms", 0.0)
            dn = timings.get("draft_n", 0)
            da = timings.get("draft_n_accepted", 0)
            if pps:
                tps_list.append(pps)
            if pm:
                ttft_list.append(pm)
            if dn:
                mtp_acc.append(da / dn * 100.0)

            status = "PASS" if ok else "FAIL"
            retry_note = " (Passed with Hint)" if (retried and ok) else (" (Failed with Hint)" if retried else "")
            label_col = f"[{tag}] {case['bench']}"
            print(
                f" {id_str:>5} {label_col:<26} | {status:<4} | "
                f"{gen_tok:5d} tokens | {pps:5.1f} tok/s | Official Qwen4-35B-A3B: {case['q4_ref']:>4}%{retry_note}",
                flush=True,
            )
            if not ok:
                snippet = re.sub(r"\s+", " ", (ans or "").strip())[:160]
                msg = detail or "Assertion/check failed"
                print(f"   └─ [ERR DETAIL] {msg}" + (f" | Output: {snippet}" if snippet else ""), flush=True)
        except urllib.error.HTTPError as e:
            body = e.read().decode("utf-8", errors="replace").strip()
            print(f" {id_str:>5} [ERR] {case['bench']:<19} | ERR  | HTTP {e.code}: {body[:160]}", flush=True)
        except Exception as e:
            print(f" {id_str:>5} [ERR] {case['bench']:<19} | ERR  | {e}", flush=True)

    print("")
    print("-" * WIDTH)
    print(f" Benchmark Complete. Score Summary of {MODEL_ID}:")
    print(f" {'Category':<24} | {'Local Result':<16} | {'Gen Tokens':<12} | {'Qwen4-35B-A3B Ref':<18} | {'Status'}")
    print("-" * WIDTH)

    tot_pass = tot_cases = 0
    for _, cname, _ in CATEGORIES:
        if cname not in cat_stats:
            continue
        st = cat_stats[cname]
        p, t = st["pass"], st["total"]
        tot_pass += p
        tot_cases += t
        pct = (p / t * 100.0) if t else 0.0
        res_str = f"{p:2d}/{t:2d} ({pct:5.1f}%)"
        tok_str = f"{st['gen_tok']:,} tok"
        cat_status = "PASS" if p == t else ("PARTIAL" if p > 0 else "FAIL")
        print(f" {cname:<24} | {res_str:<16} | {tok_str:<12} | {avg_ref(st['q4']):<18} | {cat_status}")

    overall = (tot_pass / tot_cases * 100.0) if tot_cases else 0.0
    avg_tps = sum(tps_list) / len(tps_list) if tps_list else 0.0
    avg_pm = sum(ttft_list) / len(ttft_list) if ttft_list else 0.0
    avg_mtp = sum(mtp_acc) / len(mtp_acc) if mtp_acc else 0.0
    avg_gen = (tot_gen_tok / tot_cases) if tot_cases else 0.0

    print("-" * WIDTH)
    print(f" Overall Score     : {tot_pass}/{tot_cases} ({overall:.1f}%)")
    print(
        f" Token Usage       : Prompt: {tot_prompt_tok:,} | Generated: {tot_gen_tok:,} | "
        f"Total: {tot_prompt_tok + tot_gen_tok:,} (Avg Gen: {avg_gen:.1f} tok/test)"
    )
    print(f" Perf & MTP Stats  : {avg_tps:.2f} tok/s | Avg Prefill: {avg_pm:.1f} ms | Avg MTP Accept: {avg_mtp:.1f}%")
    print("=" * WIDTH)
    input("\nPress Enter to return to Main Menu.")


def print_menu():
    print("")
    print("=" * WIDTH)
    print(f" [100] LLM Benchmark Suite (30 Hard Tests: Text + Vision)")
    print(f" Active Endpoint: {API_BASE_URL} | Active Model: {MODEL_ID}")
    print(f" Matrix Baseline: Official Qwen4-35B-A3B Benchmark")
    print("=" * WIDTH)
    print(f" [A] Full Detailed Suite [1-30]")
    print(f" [B] Quick Smoke Test [1, 9, 15, 19, 25]")

    for idx, (cid, cname, key) in enumerate(CATEGORIES, 1):
        items = [b for b in BENCHMARKS if b["cat_id"] == cid]
        id_range = f"[{items[0]['id']}-{items[-1]['id']}]"
        print(f" [{key}] {cname} {id_range}")
        half = (len(items) + 1) // 2
        for i in range(half):
            left = items[i]
            l_id = f"[{left['id']}]"
            l_str = f"  {l_id:>4} {left['bench']:<19} - {left['desc']:<30}"
            if i + half < len(items):
                right = items[i + half]
                r_id = f"[{right['id']}]"
                r_str = f"{r_id:>4} {right['bench']:<19} - {right['desc']:<30}"
            else:
                r_str = ""
            print(f"{l_str} | {r_str}")
        print("=" * WIDTH if idx == len(CATEGORIES) else "-" * WIDTH)


def main():
    resolve_connection()
    if not select_model():
        sys.exit(1)

    cat_by_key = {key: (cid, cname) for cid, cname, key in CATEGORIES}

    while True:
        print_menu()
        choice = input("Run Benchmark by Number [1]-[30] or [A]-[G] (Blank to Quit): ").strip().upper()
        if not choice or choice in ("Q", "QUIT", "EXIT"):
            print("[INFO] Exiting Benchmark Suite.")
            break
        if choice == "A":
            run_suite(BENCHMARKS, "Full Test [1-30]")
        elif choice == "B":
            quick = [b for b in BENCHMARKS if b["id"] in QUICK_TEST_IDS]
            run_suite(quick, "Quick Test (5 Representative Benchmarks)")
        elif choice in cat_by_key:
            cid, cname = cat_by_key[choice]
            subset = [b for b in BENCHMARKS if b["cat_id"] == cid]
            run_suite(subset, f"Category [{choice}]: {cname}")
        elif choice.isdigit() and 1 <= int(choice) <= len(BENCHMARKS):
            target = [b for b in BENCHMARKS if b["id"] == int(choice)]
            run_suite(target, f"Single Test [{choice}]: {target[0]['bench']}")
        else:
            print("[ERROR] Invalid selection. Enter [1]-[30], [A]-[G], or Blank to Quit.")


if __name__ == "__main__":
    main()
PYEOF

python3 "$PY_SCRIPT"
