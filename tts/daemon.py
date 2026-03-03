#!/usr/bin/env python3
"""
TTS Daemon for macOS — Claude Code Speech Sentinel

Three modes (set in config/tts.json):
  sentinel (default) — quiet by default; speaks heartbeat every N minutes,
                       completion summaries, destructive-command warnings, and
                       errors.  Desktop + phone push on every completion.
  verbose            — narrates reasoning, tool calls, and outcomes (old behaviour).
  silent             — no audio at all; desktop + phone push notifications only.

Socket commands (JSON, newline-terminated):
  {"cmd": "speak",  "text": "...", "urgency": "normal|low|error|completion"}
  {"cmd": "notify", "title": "...", "body": "...", "priority": "default|high|urgent"}
  {"cmd": "clear"}   — drain queue + reset heartbeat timer (sent at turn start)
  {"cmd": "ping"}    — health-check; replies {"status": "ok"}
  {"cmd": "stop"}    — graceful shutdown
"""

import collections
import json
import logging
import os
import queue
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import wave

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
_SCRIPT_DIR   = os.path.dirname(os.path.abspath(__file__))
_SPEECH_DIR   = os.path.dirname(_SCRIPT_DIR)
CONFIG_PATH   = os.path.join(_SPEECH_DIR, "config", "tts.json")
EARCON_SCRIPT = os.path.join(_SPEECH_DIR, "tts", "earcon.sh")
HASH_FILE     = "/tmp/tts_last_assistant_hash"
SOCKET_PATH   = "/tmp/tts_daemon.sock"
PID_FILE      = "/tmp/tts_daemon.pid"
LOG_FILE      = "/tmp/tts_daemon.log"
SPEAKING_FILE = "/tmp/tts_speaking"

# ---------------------------------------------------------------------------
# Urgency tiers
# "completion" is unlimited and passes through even in sentinel mode.
# "error"      is unlimited and passes through in sentinel mode.
# "normal"/"low" are suppressed in sentinel mode.
# ---------------------------------------------------------------------------
_RATE_LIMITS = {
    "low":        4,
    "normal":     12,
    "error":      float("inf"),
    "completion": float("inf"),
}

# Which urgency levels each mode allows through to the speaker
_MODE_ALLOWS = {
    "silent":   frozenset(),                                      # no audio
    "sentinel": frozenset({"error", "completion"}),               # signal only
    "verbose":  frozenset({"low", "normal", "error", "completion"}),  # everything
}

DEFAULT_CONFIG = {
    "voice":              "Samantha",
    "rate":               180,
    "max_chars":          350,
    "engine":             "say",
    "smart_narrate":      False,
    "mode":               "sentinel",
    "heartbeat":          True,
    "heartbeat_interval": 120,
    "notify_desktop":     True,
    "ntfy_topic":         "",
    "ntfy_priority":      "default",
}

_NARRATE_PROMPT = (
    "You are a real-time audio narrator for an AI coding assistant. "
    "Transform the reasoning into a crisp spoken sentence.\n\n"
    "Rules:\n"
    "- 1-2 sentences, under 120 characters total\n"
    "- Start with an action verb or discovery (Fixing / Found / Checking / Adding / Removing)\n"
    "- Name the specific file, bug, or change — not just 'the code'\n"
    "- Drop filler: no 'I'm going to', 'Let me', 'I need to', 'I will'\n"
    "- If already concise (under 60 chars), return it unchanged\n\n"
    "Output ONLY the narration — no quotes, no explanation."
)

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
logging.basicConfig(
    filename=LOG_FILE,
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
log = logging.getLogger("tts_daemon")


# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
def load_config():
    cfg = dict(DEFAULT_CONFIG)
    try:
        with open(CONFIG_PATH, encoding="utf-8") as f:
            user = json.load(f)
        # strip comment keys before merging
        cfg.update({k: v for k, v in user.items() if not k.startswith("_")})
    except FileNotFoundError:
        pass
    except Exception as e:
        log.warning("Could not load config: %s", e)
    return cfg


# ---------------------------------------------------------------------------
# Text sanitisation
# ---------------------------------------------------------------------------
_RE_FENCED   = re.compile(r"```.*?```",       re.DOTALL)
_RE_INLINE   = re.compile(r"`[^`]*`")
_RE_URL      = re.compile(r"https?://\S+")
_RE_ABS_PATH = re.compile(r"(?<!\S)/(?:[^\s/]{1,120}/)+([^\s/,.;:!?()\[\]\"\']{1,80})")
_RE_HEADER   = re.compile(r"^#{1,6}\s+",      re.MULTILINE)
_RE_BOLD     = re.compile(r"\*{1,2}([^*\n]*)\*{1,2}")
_RE_ITALIC   = re.compile(r"_{1,2}([^_\n]*)_{1,2}")
_RE_MDLINK   = re.compile(r"\[([^\]]*)\]\([^\)]*\)")
_RE_BULLETS  = re.compile(r"^\s*[-*+]\s+",    re.MULTILINE)
_RE_NUMBERED = re.compile(r"^\s*\d+\.\s+",    re.MULTILINE)
_RE_SPACES   = re.compile(r"\s+")


def sanitise(text: str, max_chars: int) -> str:
    text = _RE_FENCED.sub("", text)
    text = _RE_INLINE.sub("", text)
    text = _RE_URL.sub("", text)
    text = _RE_ABS_PATH.sub(r"\1", text)
    text = _RE_HEADER.sub("", text)
    text = _RE_BOLD.sub(r"\1", text)
    text = _RE_ITALIC.sub(r"\1", text)
    text = _RE_MDLINK.sub(r"\1", text)
    text = _RE_BULLETS.sub("", text)
    text = _RE_NUMBERED.sub("", text)
    text = _RE_SPACES.sub(" ", text).strip()
    if len(text) > max_chars:
        positions = [text.rfind(e, 0, max_chars) for e in [". ", "! ", "? "]]
        pos = max((p for p in positions if p > max_chars // 2), default=-1)
        if pos != -1:
            text = text[:pos + 1]
        else:
            cut = text.rfind(" ", 0, max_chars)
            text = text[:cut if cut != -1 else max_chars] + "..."
    return text


# ---------------------------------------------------------------------------
# TTS engine lazy-loaders
# ---------------------------------------------------------------------------
_kokoro_lock     = threading.Lock()
_kokoro_instance = None


def _get_kokoro(cfg: dict):
    global _kokoro_instance
    if _kokoro_instance is not None:
        return _kokoro_instance
    with _kokoro_lock:
        if _kokoro_instance is not None:
            return _kokoro_instance
        try:
            from kokoro_onnx import Kokoro
        except ImportError:
            log.error("kokoro-onnx not installed. Run: pip install kokoro-onnx")
            return None
        data_dir      = cfg.get("kokoro_data_dir", os.path.expanduser("~/.local/share/kokoro"))
        model         = cfg.get("kokoro_model",         os.path.join(data_dir, "model.onnx"))
        voices_bundle = cfg.get("kokoro_voices_bundle", os.path.join(data_dir, "voices-v1.0.bin"))
        if not os.path.exists(model):
            log.error("Kokoro model not found: %s", model)
            return None
        if not os.path.exists(voices_bundle):
            log.error("Kokoro voices bundle not found: %s", voices_bundle)
            return None
        try:
            _kokoro_instance = Kokoro(model, voices_bundle)
            log.info("Kokoro loaded: model=%s voices=%s",
                     os.path.basename(model), os.path.basename(voices_bundle))
            return _kokoro_instance
        except Exception as e:
            log.error("Failed to load Kokoro: %s", e)
            return None


_piper_lock     = threading.Lock()
_piper_instance = None


def _get_piper(cfg: dict):
    global _piper_instance
    if _piper_instance is not None:
        return _piper_instance
    with _piper_lock:
        if _piper_instance is not None:
            return _piper_instance
        try:
            from piper.voice import PiperVoice
        except ImportError:
            log.error("piper-tts not installed. Run: pip install piper-tts")
            return None
        model = cfg.get("piper_model", "")
        if not model or not os.path.exists(model):
            log.error("piper_model not set or not found: %r", model)
            return None
        try:
            _piper_instance = PiperVoice.load(model)
            log.info("Piper loaded from %s", model)
            return _piper_instance
        except Exception as e:
            log.error("Failed to load Piper: %s", e)
            return None


# ---------------------------------------------------------------------------
# Desktop + phone notifications
# ---------------------------------------------------------------------------

def send_desktop_notification(title: str, body: str):
    """macOS notification centre via osascript."""
    # Escape double-quotes so the AppleScript string is valid
    t = title.replace('"', '\\"')
    b = body.replace('"', '\\"')
    script = f'display notification "{b}" with title "{t}" sound name "Glass"'
    try:
        subprocess.Popen(["osascript", "-e", script])
        log.info("Desktop notification: %s", title)
    except Exception as e:
        log.warning("Desktop notification failed: %s", e)


def send_ntfy(topic: str, title: str, body: str, priority: str = "default"):
    """Push notification via ntfy.sh — free, no account required.

    Users subscribe at https://ntfy.sh/<topic> or via the ntfy app.
    Topic should be something unique like 'claude-done-abc123'.
    """
    if not topic or not body:
        return
    # ntfy priority: min | low | default | high | urgent
    valid = {"min", "low", "default", "high", "urgent"}
    if priority not in valid:
        priority = "default"
    try:
        req = urllib.request.Request(
            f"https://ntfy.sh/{topic}",
            data=body.encode("utf-8"),
            headers={
                "Title":    title,
                "Priority": priority,
                "Tags":     "computer,white_check_mark",
            },
        )
        with urllib.request.urlopen(req, timeout=8):
            pass
        log.info("ntfy push sent (topic=%s priority=%s): %.60s", topic, priority, body)
    except Exception as e:
        log.warning("ntfy push failed (topic=%s): %s", topic, e)


def dispatch_notification(title: str, body: str, priority: str, cfg: dict):
    """Send desktop and/or phone notification based on config."""
    if cfg.get("notify_desktop", True):
        send_desktop_notification(title, body)
    topic = cfg.get("ntfy_topic", "").strip()
    if topic:
        send_ntfy(topic, title, body, priority)


# ---------------------------------------------------------------------------
# Heartbeat thread
# Fires in sentinel mode only. Every `heartbeat_interval` seconds of silence
# it speaks "Still working, N minutes in" so you know Claude is alive even
# when you've stepped away from the screen.
# ---------------------------------------------------------------------------

class HeartbeatThread(threading.Thread):
    """Speaks a periodic 'still working' update in sentinel mode."""

    def __init__(self, speaker: "Speaker", cfg: dict):
        super().__init__(daemon=True, name="heartbeat")
        self.speaker    = speaker
        self.cfg        = cfg
        self._shutdown  = threading.Event()

    def shutdown(self):
        self._shutdown.set()

    def run(self):
        if not self.cfg.get("heartbeat", True):
            return
        if self.cfg.get("mode", "sentinel") not in ("sentinel",):
            return

        interval = int(self.cfg.get("heartbeat_interval", 120))
        log.info("Heartbeat thread started (interval=%ds, mode=sentinel)", interval)

        # Poll every 5 seconds; fire when idle >= interval AND a turn is active
        while not self._shutdown.wait(5):
            now        = time.time()
            idle       = now - self.speaker.last_speech_time
            turn_age   = now - self.speaker.turn_start_time

            if idle < interval:
                continue
            if turn_age < interval:
                # Turn just started — don't fire before the first interval
                continue

            minutes = int(turn_age // 60)
            if minutes < 1:
                continue

            label = f"{minutes} minute{'s' if minutes != 1 else ''}"
            self.speaker.enqueue(f"Still working, {label} in.", "normal")
            # Advance last_speech_time so we don't fire every 5s after the first
            self.speaker.last_speech_time = time.time()


# ---------------------------------------------------------------------------
# Speaker thread
# ---------------------------------------------------------------------------

class Speaker(threading.Thread):
    """Consumes the speech queue and calls the TTS engine sequentially."""

    def __init__(self, cfg: dict):
        super().__init__(daemon=True)
        self.cfg             = cfg
        self._queue          = queue.Queue()
        self._current        = None
        self._lock           = threading.Lock()
        self._shutdown       = threading.Event()
        self._narrate_fails  = 0
        self._narrate_reset  = 0.0
        self._speech_log     = collections.deque()
        self._recent_spoken: collections.deque = collections.deque(maxlen=8)

        # Heartbeat / session tracking (written by HeartbeatThread & clear())
        self.last_speech_time = time.time()
        self.turn_start_time  = time.time()

    # ---- public interface -------------------------------------------------

    def enqueue(self, text: str, urgency: str = "normal"):
        self.last_speech_time = time.time()
        self._queue.put((text, urgency))

    def clear(self):
        """Kill current speech, drain queue, reset heartbeat timers."""
        with self._lock:
            proc = self._current
        if proc and proc.poll() is None:
            proc.kill()
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
        while not self._queue.empty():
            try:
                self._queue.get_nowait()
            except queue.Empty:
                break
        self.turn_start_time  = time.time()
        self.last_speech_time = time.time()
        log.info("Queue cleared / turn reset")

    def shutdown(self):
        self._shutdown.set()
        self.clear()
        self._queue.put(None)

    # ---- mode filtering ---------------------------------------------------

    def _mode_allows(self, urgency: str) -> bool:
        mode    = self.cfg.get("mode", "sentinel")
        allowed = _MODE_ALLOWS.get(mode, _MODE_ALLOWS["verbose"])
        return urgency in allowed

    # ---- rate limiting ----------------------------------------------------

    def _check_rate(self, urgency: str) -> bool:
        limit = _RATE_LIMITS.get(urgency, 12)
        if limit == float("inf"):
            return True
        now    = time.time()
        cutoff = now - 60.0
        while self._speech_log and self._speech_log[0][0] < cutoff:
            self._speech_log.popleft()
        count = sum(1 for _, u in self._speech_log if u == urgency)
        if count >= limit:
            log.info("Rate limit: skipping (urgency=%s, %d/%d in window)", urgency, count, int(limit))
            return False
        self._speech_log.append((now, urgency))
        return True

    # ---- repetition suppression ------------------------------------------

    def _is_repetition(self, text: str, urgency: str) -> bool:
        if urgency in ("error", "completion"):
            return False
        words = set(re.sub(r"[^\w\s]", "", text.lower()).split())
        if len(words) < 6:
            return False
        for prev_words in self._recent_spoken:
            if not prev_words:
                continue
            union = len(words | prev_words)
            if union and len(words & prev_words) / union >= 0.75:
                log.info("Repetition suppressed (%.60s…)", text)
                return True
        return False

    # ---- main loop -------------------------------------------------------

    def run(self):
        while not self._shutdown.is_set():
            try:
                item = self._queue.get(timeout=0.5)
            except queue.Empty:
                continue
            if item is None:
                break
            text, urgency = item
            self._speak(text, urgency)

    # ---- smart narration -------------------------------------------------

    def _narrate(self, text: str) -> str:
        if self._narrate_fails >= 3:
            if time.time() - self._narrate_reset < 60:
                return text
            self._narrate_fails = 0

        api_key = self.cfg.get("anthropic_api_key") or os.environ.get("ANTHROPIC_API_KEY", "")
        if not api_key:
            return text

        model   = self.cfg.get("narrate_model", "claude-haiku-4-5-20251001")
        payload = json.dumps({
            "model":      model,
            "max_tokens": 80,
            "system":     _NARRATE_PROMPT,
            "messages":   [{"role": "user", "content": text[:600]}],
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
            with urllib.request.urlopen(req, timeout=5) as resp:
                result   = json.loads(resp.read())
                narrated = result["content"][0]["text"].strip()
                if narrated:
                    self._narrate_fails = 0
                    log.info("Narrated: %.80s", narrated)
                    return narrated
        except Exception as e:
            self._narrate_fails += 1
            self._narrate_reset = time.time()
            log.warning("Smart narrate failed (%d/3): %s", self._narrate_fails, e)
        return text

    # ---- speak -----------------------------------------------------------

    def _speak(self, text: str, urgency: str = "normal"):
        # --- Mode gate (sentinel only lets error + completion through) ---
        if not self._mode_allows(urgency):
            log.debug("Mode '%s': suppressed %r", self.cfg.get("mode"), text[:50])
            return

        if not self._check_rate(urgency):
            return

        if self.cfg.get("smart_narrate") and urgency not in ("low", "completion"):
            text = self._narrate(text)

        clean = sanitise(text, self.cfg.get("max_chars", 350))
        if not clean:
            return

        if self._is_repetition(clean, urgency):
            return
        self._recent_spoken.append(
            set(re.sub(r"[^\w\s]", "", clean.lower()).split())
        )

        if urgency == "error":
            _play_earcon_async("urgent")
            time.sleep(0.45)

        log.info("Speaking (mode=%s urgency=%s %dch): %.80s",
                 self.cfg.get("mode"), urgency, len(clean), clean)
        engine = self.cfg.get("engine", "say")
        try:
            open(SPEAKING_FILE, "w").close()
        except OSError:
            pass
        try:
            if engine == "kokoro":
                self._speak_kokoro(clean)
            elif engine == "piper":
                self._speak_piper(clean)
            elif engine == "elevenlabs":
                self._speak_elevenlabs(clean)
            elif engine == "openai":
                self._speak_openai(clean)
            else:
                self._speak_say(clean, urgency)
        finally:
            try:
                os.unlink(SPEAKING_FILE)
            except OSError:
                pass

    def _speak_say(self, text: str, urgency: str = "normal"):
        if urgency == "error":
            text = re.sub(r"(\b\d+\b)", r"[[slnc 300]]\1", text, count=1)
        cmd = ["say", "-v", self.cfg.get("voice", "Samantha"),
               "-r", str(self.cfg.get("rate", 180)), text]
        try:
            proc = subprocess.Popen(cmd)
            with self._lock:
                self._current = proc
            proc.wait()
        except Exception as e:
            log.error("say command failed: %s", e)
        finally:
            with self._lock:
                self._current = None

    def _speak_openai(self, text: str):
        api_key = self.cfg.get("openai_api_key") or os.environ.get("OPENAI_API_KEY", "")
        if not api_key:
            log.error("No OPENAI_API_KEY — falling back to say")
            self._speak_say(text)
            return
        payload = json.dumps({
            "model": self.cfg.get("openai_model", "tts-1-hd"),
            "voice": self.cfg.get("openai_voice", "nova"),
            "input": text,
            "speed": self.cfg.get("openai_speed", 1.0),
        }).encode()
        req = urllib.request.Request(
            "https://api.openai.com/v1/audio/speech",
            data=payload,
            headers={"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"},
        )
        tmp_path = None
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tmp:
                    shutil.copyfileobj(resp, tmp)
                    tmp_path = tmp.name
            proc = subprocess.Popen(["afplay", tmp_path])
            with self._lock:
                self._current = proc
            proc.wait()
        except Exception as e:
            log.error("OpenAI TTS failed: %s — falling back to say", e)
            self._speak_say(text)
        finally:
            with self._lock:
                self._current = None
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass

    def _speak_elevenlabs(self, text: str):
        import ssl
        api_key = self.cfg.get("elevenlabs_api_key") or os.environ.get("ELEVENLABS_API_KEY", "")
        if not api_key:
            log.error("No ELEVENLABS_API_KEY — falling back to say")
            self._speak_say(text)
            return
        voice_id = self.cfg.get("elevenlabs_voice_id", "21m00Tcm4TlvDq8ikWAM")
        payload = json.dumps({
            "text": text,
            "model_id": self.cfg.get("elevenlabs_model", "eleven_turbo_v2_5"),
            "voice_settings": {"stability": 0.5, "similarity_boost": 0.8,
                               "style": 0.3, "use_speaker_boost": True},
        }).encode()
        req = urllib.request.Request(
            f"https://api.elevenlabs.io/v1/text-to-speech/{voice_id}",
            data=payload,
            headers={"xi-api-key": api_key, "Content-Type": "application/json",
                     "Accept": "audio/mpeg"},
        )
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        tmp_path = None
        try:
            with urllib.request.urlopen(req, timeout=15, context=ctx) as resp:
                with tempfile.NamedTemporaryFile(suffix=".mp3", delete=False) as tmp:
                    shutil.copyfileobj(resp, tmp)
                    tmp_path = tmp.name
            proc = subprocess.Popen(["afplay", tmp_path])
            with self._lock:
                self._current = proc
            proc.wait()
        except Exception as e:
            log.error("ElevenLabs TTS failed: %s — falling back to say", e)
            self._speak_say(text)
        finally:
            with self._lock:
                self._current = None
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass

    def _speak_kokoro(self, text: str):
        voice = self.cfg.get("kokoro_voice", "af_heart")
        ko    = _get_kokoro(self.cfg)
        if ko is None:
            self._speak_say(text)
            return
        speed = float(self.cfg.get("kokoro_speed", 1.1))
        lang  = self.cfg.get("kokoro_lang", "en-us")

        try:
            import numpy as np
        except ImportError:
            self._speak_say(text)
            return

        sentences = [s.strip() for s in re.split(r'(?<=[.!?])\s+', text.strip()) if s.strip()]
        if not sentences:
            return

        audio_q: queue.Queue = queue.Queue()

        def _synth():
            for sent in sentences:
                try:
                    samples, sr = ko.create(sent, voice=voice, speed=speed, lang=lang)
                    pcm = (np.clip(samples, -1.0, 1.0) * 32767).astype(np.int16)
                    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
                        p = tmp.name
                    with wave.open(p, "w") as wf:
                        wf.setnchannels(1); wf.setsampwidth(2)
                        wf.setframerate(sr); wf.writeframes(pcm.tobytes())
                    audio_q.put(p)
                except Exception as exc:
                    log.error("Kokoro synth error: %s", exc)
            audio_q.put(None)

        threading.Thread(target=_synth, daemon=True).start()

        try:
            while True:
                try:
                    p = audio_q.get(timeout=30)
                except queue.Empty:
                    log.error("Kokoro synth timed out")
                    break
                if p is None:
                    break
                try:
                    proc = subprocess.Popen(["afplay", p])
                    with self._lock:
                        self._current = proc
                    proc.wait()
                except Exception as exc:
                    log.error("afplay error: %s", exc)
                finally:
                    with self._lock:
                        self._current = None
                    try:
                        os.unlink(p)
                    except OSError:
                        pass
        except Exception as e:
            log.error("Kokoro TTS failed: %s — falling back to say", e)
            self._speak_say(text)

    def _speak_piper(self, text: str):
        pv = _get_piper(self.cfg)
        if pv is None:
            self._speak_say(text)
            return
        tmp_path = None
        try:
            with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
                tmp_path = tmp.name
            with wave.open(tmp_path, "w") as wf:
                pv.synthesize(text, wf)
            proc = subprocess.Popen(["afplay", tmp_path])
            with self._lock:
                self._current = proc
            proc.wait()
        except Exception as e:
            log.error("Piper TTS failed: %s — falling back to say", e)
            self._speak_say(text)
        finally:
            with self._lock:
                self._current = None
            if tmp_path and os.path.exists(tmp_path):
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass


# ---------------------------------------------------------------------------
# Earcon helper
# ---------------------------------------------------------------------------

def _play_earcon_async(kind: str):
    if os.path.isfile(EARCON_SCRIPT) and os.access(EARCON_SCRIPT, os.X_OK):
        try:
            subprocess.Popen([EARCON_SCRIPT, kind])
        except Exception:
            pass


# ---------------------------------------------------------------------------
# Socket server
# ---------------------------------------------------------------------------

def handle_client(conn: socket.socket, speaker: Speaker):
    cfg = speaker.cfg
    try:
        conn.settimeout(10.0)
        with conn.makefile("r") as f:
            for raw in f:
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    msg = json.loads(raw)
                except json.JSONDecodeError:
                    log.warning("Bad JSON: %s", raw[:120])
                    continue

                cmd = msg.get("cmd")

                if cmd == "speak":
                    text    = msg.get("text", "").strip()
                    urgency = msg.get("urgency", "normal")
                    if urgency not in _RATE_LIMITS:
                        urgency = "normal"
                    if text:
                        speaker.enqueue(text, urgency)

                elif cmd == "notify":
                    # Bypasses the speaker queue — goes straight to OS/phone.
                    # Always fires regardless of mode (sentinel/silent/verbose).
                    title    = msg.get("title", "Claude Code")
                    body     = msg.get("body", "").strip()
                    priority = msg.get("priority", cfg.get("ntfy_priority", "default"))
                    if body:
                        threading.Thread(
                            target=dispatch_notification,
                            args=(title, body, priority, cfg),
                            daemon=True,
                        ).start()

                elif cmd == "clear":
                    speaker.clear()

                elif cmd == "ping":
                    try:
                        conn.sendall(b'{"status": "ok"}\n')
                    except OSError:
                        pass

                elif cmd == "stop":
                    log.info("Received stop command")
                    os.kill(os.getpid(), signal.SIGTERM)

                else:
                    log.warning("Unknown cmd: %s", cmd)

    except Exception as e:
        log.debug("Client handler error: %s", e)
    finally:
        try:
            conn.close()
        except OSError:
            pass


def run_server(speaker: Speaker, heartbeat: HeartbeatThread):
    try:
        os.unlink(SOCKET_PATH)
    except FileNotFoundError:
        pass

    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(SOCKET_PATH)
    os.chmod(SOCKET_PATH, 0o600)
    srv.listen(16)
    srv.settimeout(1.0)
    log.info("Listening on %s (mode=%s)", SOCKET_PATH, speaker.cfg.get("mode", "sentinel"))

    shutdown_event = threading.Event()

    def _sigterm(signum, frame):
        log.info("SIGTERM received, shutting down")
        shutdown_event.set()

    signal.signal(signal.SIGTERM, _sigterm)
    signal.signal(signal.SIGINT,  _sigterm)

    while not shutdown_event.is_set():
        try:
            conn, _ = srv.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        t = threading.Thread(target=handle_client, args=(conn, speaker), daemon=True)
        t.start()

    srv.close()
    heartbeat.shutdown()
    speaker.shutdown()
    try:
        os.unlink(SOCKET_PATH)
    except OSError:
        pass
    try:
        os.unlink(PID_FILE)
    except OSError:
        pass
    log.info("Daemon exited cleanly")


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def write_pid():
    with open(PID_FILE, "w") as f:
        f.write(str(os.getpid()))


def main():
    log.info("TTS daemon starting (pid=%d)", os.getpid())
    write_pid()

    for path in (HASH_FILE, HASH_FILE + ".lock"):
        try:
            open(path, "w").close()
        except OSError:
            pass

    cfg       = load_config()
    speaker   = Speaker(cfg)
    heartbeat = HeartbeatThread(speaker, cfg)

    speaker.start()
    heartbeat.start()

    mode = cfg.get("mode", "sentinel")
    log.info("Mode: %s | heartbeat: %s (%ds) | ntfy: %s | desktop: %s",
             mode,
             cfg.get("heartbeat", True),
             cfg.get("heartbeat_interval", 120),
             "yes" if cfg.get("ntfy_topic") else "no",
             cfg.get("notify_desktop", True))

    # Eager-load Kokoro so first utterance has no cold-start delay
    if cfg.get("engine") == "kokoro":
        threading.Thread(target=lambda: _get_kokoro(cfg), daemon=True,
                         name="kokoro-warmup").start()
        log.info("Kokoro warm-up thread started")

    run_server(speaker, heartbeat)


if __name__ == "__main__":
    main()
