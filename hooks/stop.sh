#!/usr/bin/env python3
# Stop hook: completion chime + spoken summary + desktop/phone notification.
#
# Two parallel outputs:
#
#   SPOKEN (TTS, urgency=completion):
#     LLM-generated concise sentence — natural language, conversational.
#     "Fixed JWT validation — all 47 tests passing now."
#
#   NOTIFICATION (desktop + phone push):
#     Factual session digest — glanceable, verifiable.
#     "auth.py, user_model.py edited  ·  47 tests ✓  ·  6 min"
#
# "completion" urgency bypasses mode filtering — fires in sentinel/verbose/silent.
# Notifications always fire regardless of mode.

import sys
import json
import os
import socket
import subprocess
import re
import hashlib
import fcntl
import time
import urllib.request

_SPEECH_DIR    = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EARCON         = os.path.join(_SPEECH_DIR, "tts", "earcon.sh")
CONFIG_PATH    = os.path.join(_SPEECH_DIR, "config", "tts.json")
HASH_FILE      = "/tmp/tts_last_assistant_hash"
HIGHLIGHT_FILE = "/tmp/vscode_highlight"
TURN_START     = "/tmp/tts_turn_start"
SESSION_LOG    = "/tmp/tts_session_events"
SOCKET_PATH    = "/tmp/tts_daemon.sock"

_SUMMARY_PROMPT = (
    "You are announcing what an AI coding assistant just finished. "
    "Write exactly 1-2 punchy sentences, max 80 words. "
    "Start with a past-tense action verb: Added, Fixed, Created, Updated, "
    "Rewrote, Removed, Optimised, Debugged, Refactored. "
    "Name specific files, functions, or features — be concrete. "
    "Sound like a brief, excited headline. "
    "No filler: no 'I have', no 'The assistant', no 'In summary', no 'Here is'."
)


# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
def load_config() -> dict:
    try:
        with open(CONFIG_PATH, encoding="utf-8") as f:
            return {k: v for k, v in json.load(f).items() if not k.startswith("_")}
    except Exception:
        return {}


# ---------------------------------------------------------------------------
# Session events → factual digest for notification body
# ---------------------------------------------------------------------------
def read_session_events() -> list[dict]:
    events = []
    try:
        with open(SESSION_LOG, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    try:
                        events.append(json.loads(line))
                    except Exception:
                        pass
    except FileNotFoundError:
        pass
    return events


def build_factual_digest(events: list[dict], duration: str) -> tuple[str, bool]:
    """Build a glanceable notification body and return (body, had_errors).

    Example: "auth.py, user_model.py  ·  47 tests ✓  ·  6 min"
    """
    # Files written — deduplicated, preserving order
    files: list[str] = []
    seen: set[str] = set()
    for e in events:
        if e.get("t") == "write":
            f = e.get("f", "")
            if f and f not in seen:
                files.append(f)
                seen.add(f)

    # Last test result
    test_events = [e for e in events if e.get("t") == "test"]
    last_test   = test_events[-1] if test_events else None

    # Errors
    error_events = [e for e in events if e.get("t") == "error"]
    had_errors   = bool(error_events) or (last_test and last_test.get("fail", 0) > 0)

    parts: list[str] = []

    if files:
        n = len(files)
        if n == 1:
            parts.append(files[0])
        elif n <= 4:
            parts.append(", ".join(files))
        else:
            parts.append(f"{n} files edited")

    if last_test:
        p, f = last_test.get("pass", 0), last_test.get("fail", 0)
        if f == 0:
            parts.append(f"{p} tests ✓")
        else:
            parts.append(f"{f} failed / {p} passed")
    elif error_events:
        parts.append(f"{len(error_events)} error(s)")

    if duration:
        parts.append(duration)

    body = "  ·  ".join(parts) if parts else ""
    return body, had_errors


# ---------------------------------------------------------------------------
# Task duration
# ---------------------------------------------------------------------------
def task_duration_label() -> str:
    try:
        ts   = float(open(TURN_START).read().strip())
        secs = int(time.time() - ts)
        if secs < 60:
            return f"{secs}s"
        mins = secs // 60
        return f"{mins} min" + ("s" if mins != 1 else "")
    except Exception:
        return ""


# ---------------------------------------------------------------------------
# LLM spoken summary
# ---------------------------------------------------------------------------
def claude_summary(text: str, cfg: dict) -> str | None:
    api_key = cfg.get("anthropic_api_key") or os.environ.get("ANTHROPIC_API_KEY", "")
    if not api_key:
        return None
    model   = cfg.get("narrate_model", "claude-haiku-4-5-20251001")
    payload = json.dumps({
        "model":      model,
        "max_tokens": 120,
        "system":     _SUMMARY_PROMPT,
        "messages":   [{"role": "user", "content": text[:2000]}],
    }).encode()
    req = urllib.request.Request(
        "https://api.anthropic.com/v1/messages",
        data=payload,
        headers={
            "x-api-key":         api_key,
            "anthropic-version": "2023-06-01",
            "content-type":      "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=6) as resp:
            result  = json.loads(resp.read())
            summary = result["content"][0]["text"].strip()
            return summary if len(summary) > 10 else None
    except Exception:
        return None


def smart_truncate(text: str, max_chars: int = 280) -> str:
    if len(text) <= max_chars:
        return text
    positions = [text.rfind(e, 0, max_chars) for e in [". ", "! ", "? "]]
    pos = max((p for p in positions if p > max_chars // 2), default=-1)
    if pos != -1:
        return text[:pos + 1]
    cut = text.rfind(" ", 0, max_chars)
    return text[:cut if cut != -1 else max_chars] + "..."


# ---------------------------------------------------------------------------
# Daemon socket helpers
# ---------------------------------------------------------------------------
def _socket_send(msg: dict):
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(5)
            s.connect(SOCKET_PATH)
            s.sendall((json.dumps(msg) + "\n").encode())
    except Exception:
        pass


def speak_completion(text: str):
    _socket_send({"cmd": "speak", "text": text, "urgency": "completion"})


def send_notify(title: str, body: str, priority: str):
    _socket_send({"cmd": "notify", "title": title, "body": body, "priority": priority})


# ---------------------------------------------------------------------------
# Earcon + VSCode navigation
# ---------------------------------------------------------------------------
def play_earcon(kind: str):
    if os.path.isfile(EARCON) and os.access(EARCON, os.X_OK):
        try:
            subprocess.Popen([EARCON, kind])
        except Exception:
            pass


def navigate_to_highlighted_file():
    import shutil
    try:
        if not os.path.exists(HIGHLIGHT_FILE):
            return
        raw = open(HIGHLIGHT_FILE, encoding="utf-8").read().strip()
        if not raw:
            return
        i2 = raw.rfind(":")
        i1 = raw.rfind(":", 0, i2)
        if i1 <= 0:
            return
        filepath   = raw[:i1]
        start_line = raw[i1 + 1:i2]
        if not os.path.isfile(filepath) or not start_line.isdigit():
            return
        code = shutil.which("code") or next(
            (p for p in [
                "/usr/local/bin/code",
                "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
            ] if os.path.isfile(p)), None
        )
        if code:
            subprocess.Popen([code, "-g", f"{filepath}:{start_line}"])
    except Exception:
        pass


# ---------------------------------------------------------------------------
# Text helpers
# ---------------------------------------------------------------------------
def strip_markdown(text: str) -> str:
    text = re.sub(r"```[\s\S]*?```", "", text)
    text = re.sub(r"`[^`]*`", "", text)
    text = re.sub(r"\[([^\]]*)\]\([^\)]*\)", r"\1", text)
    text = re.sub(r"!\[[^\]]*\]\([^\)]*\)", "", text)
    text = re.sub(r"^#{1,6}\s+", "", text, flags=re.MULTILINE)
    text = re.sub(r"\*{1,2}([^*\n]*)\*{1,2}", r"\1", text)
    text = re.sub(r"_{1,2}([^_\n]*)_{1,2}", r"\1", text)
    text = re.sub(r"^\s*[-*+]\s+", "", text, flags=re.MULTILINE)
    text = re.sub(r"^\s*\d+\.\s+", "", text, flags=re.MULTILINE)
    text = re.sub(r"^[-*_]{3,}\s*$", "", text, flags=re.MULTILINE)
    text = re.sub(r"\s+", " ", text)
    return text.strip()


def extract_text(content) -> str:
    if isinstance(content, list):
        return "".join(
            item.get("text", "") for item in content
            if isinstance(item, dict) and item.get("type") == "text"
        ).strip()
    if isinstance(content, str):
        return content.strip()
    return ""


def get_last_assistant_message(transcript_path: str) -> str | None:
    if not transcript_path or not os.path.isfile(transcript_path):
        return None
    last_text = None
    try:
        with open(transcript_path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                inner = obj.get("message", obj)
                if inner.get("role") == "assistant":
                    text = extract_text(inner.get("content", ""))
                    if text:
                        last_text = text
    except Exception:
        return None
    return last_text


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main():
    try:
        raw  = sys.stdin.read()
        data = json.loads(raw)
    except Exception:
        sys.exit(0)

    transcript_path = data.get("transcript_path", "")
    last_message    = get_last_assistant_message(transcript_path)
    if not last_message:
        sys.exit(0)

    # Dedup: skip if we already fired for this exact response
    h         = hashlib.md5(last_message.encode()).hexdigest()
    lock_file = HASH_FILE + ".lock"
    try:
        lf = open(lock_file, "w", encoding="utf-8")
        fcntl.flock(lf, fcntl.LOCK_EX)
        try:
            existing = (
                open(HASH_FILE, encoding="utf-8").read().splitlines()
                if os.path.exists(HASH_FILE) else []
            )
            if h in set(existing):
                sys.exit(0)
            existing.append(h)
            if len(existing) > 500:
                existing = existing[-500:]
            with open(HASH_FILE, "w", encoding="utf-8") as hf:
                hf.write("\n".join(existing))
        finally:
            fcntl.flock(lf, fcntl.LOCK_UN)
            lf.close()
    except Exception:
        pass

    clean = strip_markdown(last_message)
    if not clean:
        sys.exit(0)

    cfg      = load_config()
    duration = task_duration_label()
    events   = read_session_events()

    # ------------------------------------------------------------------
    # SPOKEN: LLM-rewritten natural language summary (or truncated fallback)
    # ------------------------------------------------------------------
    spoken = claude_summary(clean, cfg) or smart_truncate(clean)
    if duration:
        spoken = f"{spoken} Took {duration}."

    # ------------------------------------------------------------------
    # NOTIFICATION BODY: factual digest of what actually happened
    # ------------------------------------------------------------------
    digest, had_errors = build_factual_digest(events, duration)
    # Fall back to spoken summary if no session events were captured
    notify_body = digest if digest else spoken

    # ------------------------------------------------------------------
    # 1. Completion chime
    # ------------------------------------------------------------------
    play_earcon("success")

    # ------------------------------------------------------------------
    # 2. Speak (completion urgency bypasses mode filter in daemon)
    # ------------------------------------------------------------------
    speak_completion(spoken)

    # ------------------------------------------------------------------
    # 3. Desktop + phone notification (always fires, all modes)
    # ------------------------------------------------------------------
    if had_errors:
        title = f"Claude: Done with errors{f'  ({duration})' if duration else ''}"
        priority = "high"
    else:
        title = f"Claude: Done ✓{f'  ({duration})' if duration else ''}"
        priority = cfg.get("ntfy_priority", "default")

    send_notify(title, notify_body, priority)

    # ------------------------------------------------------------------
    # 4. Navigate to last highlighted file in VSCode
    # ------------------------------------------------------------------
    navigate_to_highlighted_file()


if __name__ == "__main__":
    main()
