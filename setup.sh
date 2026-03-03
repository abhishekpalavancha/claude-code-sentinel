#!/usr/bin/env bash
# setup.sh — One-shot installer for Claude Code Speech Narrator.
# Safe to run multiple times (idempotent).
#
# Usage:
#   ./setup.sh                      # Kokoro INT8 model (~88 MB) — default, no prompts
#   ./setup.sh --full               # Kokoro FP32 model (~310 MB, slightly better quality)
#   ./setup.sh --engine say         # macOS built-in say (instant, no download)
#   ./setup.sh --engine openai      # OpenAI TTS API (requires OPENAI_API_KEY)
#   ./setup.sh --engine elevenlabs  # ElevenLabs API  (requires ELEVENLABS_API_KEY)
#
# The VSCode extension (vscode-extension/) also runs this setup automatically
# on first activation — no manual steps needed if you use that path.

set -euo pipefail

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SPEECH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SPEECH_DIR/config/tts.json"
SETTINGS_FILE="$HOME/.claude/settings.json"
SETTINGS_BAK="$HOME/.claude/settings.json.bak.$(date +%s)"
DAEMON_PY="$SPEECH_DIR/tts/daemon.py"
SPEAK_SH="$SPEECH_DIR/tts/speak.sh"
CONTROL_SH="$SPEECH_DIR/tts/control.sh"
PID_FILE="/tmp/tts_daemon.pid"

# Kokoro model storage
KOKORO_DATA_DIR="${HOME}/.local/share/kokoro"
# kokoro-onnx 0.5+ uses models and voices bundle from the GitHub release
KOKORO_GH="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0"

# ---------------------------------------------------------------------------
# Colour helpers
# ---------------------------------------------------------------------------
GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'
BOLD='\033[1m';     RESET='\033[0m'

ok()     { printf "${GREEN}  ✓ %s${RESET}\n" "$*"; }
fail()   { printf "${RED}  ✗ %s${RESET}\n" "$*"; }
warn()   { printf "${YELLOW}  ⚠ %s${RESET}\n" "$*"; }
info()   { printf "  %s\n" "$*"; }
header() { printf "\n${BOLD}%s${RESET}\n" "$*"; }

ERRORS=0

# ---------------------------------------------------------------------------
# Parse flags
# ---------------------------------------------------------------------------
# Default: kokoro (best quality, fully local).
# Override with --engine say|openai|elevenlabs for alternative engines.
CHOSEN_ENGINE="kokoro"
USE_QUANTIZED=1   # default to INT8 quantised (~88 MB) for faster first-run
while [[ $# -gt 0 ]]; do
    case "$1" in
        --engine) CHOSEN_ENGINE="${2:-kokoro}"; shift 2 ;;
        --quantized|--quantised|-q) USE_QUANTIZED=1; shift ;;
        --full) USE_QUANTIZED=0; shift ;;   # --full for FP32 model (~310 MB)
        *) shift ;;
    esac
done

# ---------------------------------------------------------------------------
# Step 1: Prerequisites
# ---------------------------------------------------------------------------
header "1. Checking prerequisites"

if [[ "$(uname -s)" == "Darwin" ]]; then
    ok "Running on macOS"
else
    fail "This tool requires macOS (Darwin). Detected: $(uname -s)"
    exit 1
fi

if command -v python3 &>/dev/null; then
    PY_VER="$(python3 --version 2>&1)"
    ok "python3 found: $PY_VER"
else
    fail "python3 is required. Install via: brew install python"
    exit 1
fi

if command -v jq &>/dev/null; then
    ok "jq found"
else
    warn "jq not found — hooks will use python3 for JSON parsing (works fine)"
fi

# ---------------------------------------------------------------------------
# Step 2: TTS engine
# ---------------------------------------------------------------------------
header "2. TTS engine"
ok "Engine: $CHOSEN_ENGINE"

# ---------------------------------------------------------------------------
# Step 3: Install engine dependencies
# ---------------------------------------------------------------------------
header "3. Installing engine dependencies"

install_kokoro() {
    # --- Find a suitable Python (needs numpy >= 2.x for kokoro-onnx 0.5+) ---
    KOKORO_PY=""
    for py in python3.12 python3.11 python3.10 python3; do
        if command -v "$py" &>/dev/null; then
            # Try installing kokoro-onnx into this Python
            if "$py" -c "import kokoro_onnx" 2>/dev/null; then
                KOKORO_PY="$py"
                VER="$("$py" -c "import importlib.metadata; print(importlib.metadata.version('kokoro-onnx'))" 2>/dev/null || echo '?')"
                ok "kokoro-onnx already installed in $py (${VER})"
                break
            elif "$py" -m pip install --quiet kokoro-onnx 2>/dev/null; then
                KOKORO_PY="$py"
                ok "kokoro-onnx installed in $py"
                break
            fi
        fi
    done

    if [[ -z "$KOKORO_PY" ]]; then
        fail "Could not install kokoro-onnx (tried python3.10-3.12). Install manually: pip install kokoro-onnx"
        ERRORS=$((ERRORS + 1))
        return 1
    fi

    # --- model files (from kokoro-onnx GitHub releases) ---
    mkdir -p "$KOKORO_DATA_DIR"

    if [[ $USE_QUANTIZED -eq 1 ]]; then
        MODEL_FILE="kokoro-v1.0.int8.onnx"
        info "Using INT8 quantised model (~88 MB)"
    else
        MODEL_FILE="kokoro-v1.0.onnx"
        info "Using FP32 model (~310 MB, best quality) — use --quantized for smaller download"
    fi
    MODEL_LOCAL="$KOKORO_DATA_DIR/$MODEL_FILE"
    VOICES_LOCAL="$KOKORO_DATA_DIR/voices-v1.0.bin"

    _download() {
        local url="$1" dest="$2" label="$3"
        if [[ -f "$dest" ]]; then
            ok "${label} already present — skipping download"
            return 0
        fi
        info "Downloading ${label} ..."
        local tmp="${dest}.tmp"

        # curl is always present on macOS and uses the system keychain —
        # avoids the SSL_CERTIFICATE_VERIFY_FAILED error from Python's
        # urllib on Anaconda/Python.org installs that don't load system CAs.
        if command -v curl &>/dev/null; then
            curl -fSL --progress-bar -o "$tmp" "$url" 2>&1
            local rc=$?
        else
            # Fallback: Python urllib with SSL verification disabled
            # (only reached if curl is somehow absent)
            python3 - "$url" "$tmp" <<'PYEOF'
import sys, ssl, urllib.request
url, dest = sys.argv[1], sys.argv[2]
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode    = ssl.CERT_NONE
urllib.request.urlretrieve(url, dest)
PYEOF
            local rc=$?
        fi

        if [[ $rc -eq 0 ]]; then
            mv "$tmp" "$dest"
            ok "${label} downloaded"
        else
            rm -f "$tmp"
            fail "Failed to download ${label}"
            ERRORS=$((ERRORS + 1))
            return 1
        fi
    }

    # Model (from kokoro-onnx GitHub release — correct ONNX format for 0.5+)
    _download "${KOKORO_GH}/${MODEL_FILE}"  "$MODEL_LOCAL"   "Kokoro model (${MODEL_FILE})"

    # Voices bundle (single file containing all voices)
    _download "${KOKORO_GH}/voices-v1.0.bin"  "$VOICES_LOCAL"  "Kokoro voices bundle"
}

case "$CHOSEN_ENGINE" in
    kokoro)
        install_kokoro ;;
    say)
        ok "macOS 'say' requires no additional installation" ;;
    openai)
        info "Set OPENAI_API_KEY in your environment or add openai_api_key to config/tts.json"
        ok "No packages to install for OpenAI engine" ;;
    elevenlabs)
        info "Set ELEVENLABS_API_KEY in your environment or add elevenlabs_api_key to config/tts.json"
        ok "No packages to install for ElevenLabs engine" ;;
    *)
        warn "Unknown engine '$CHOSEN_ENGINE' — defaulting to say"
        CHOSEN_ENGINE="say" ;;
esac

# ---------------------------------------------------------------------------
# Step 4: Write config/tts.json
# ---------------------------------------------------------------------------
header "4. Configuration"

python3 - "$CONFIG_FILE" "$CHOSEN_ENGINE" "$KOKORO_DATA_DIR" "$USE_QUANTIZED" <<'PYEOF'
import json, os, sys

cfg_path    = sys.argv[1]
engine      = sys.argv[2]
kokoro_dir  = sys.argv[3]
quantized   = sys.argv[4] == "1"

# Load existing config (preserve user customisations)
cfg = {}
if os.path.exists(cfg_path):
    try:
        with open(cfg_path) as f:
            cfg = json.load(f)
    except Exception:
        pass

# Always update the engine choice
cfg["engine"] = engine

# Engine-specific defaults (only set if not already customised)
if engine == "kokoro":
    model_file = "kokoro-v1.0.int8.onnx" if quantized else "kokoro-v1.0.onnx"
    cfg.setdefault("kokoro_data_dir",      kokoro_dir)
    cfg.setdefault("kokoro_model",         os.path.join(kokoro_dir, model_file))
    cfg.setdefault("kokoro_voices_bundle", os.path.join(kokoro_dir, "voices-v1.0.bin"))
    cfg.setdefault("kokoro_voice",         "af_heart")
    cfg.setdefault("kokoro_speed",         1.1)
    cfg.setdefault("kokoro_lang",          "en-us")
elif engine == "say":
    cfg.setdefault("voice", "Samantha")
    cfg.setdefault("rate",  180)
elif engine == "openai":
    cfg.setdefault("openai_model", "tts-1-hd")
    cfg.setdefault("openai_voice", "nova")
elif engine == "elevenlabs":
    cfg.setdefault("elevenlabs_model", "eleven_turbo_v2_5")

# Common defaults
cfg.setdefault("max_chars", 350)

os.makedirs(os.path.dirname(cfg_path), exist_ok=True)
with open(cfg_path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")

print(f"  config/tts.json written (engine: {engine})")
PYEOF

if [[ $? -eq 0 ]]; then
    ok "config/tts.json ready"
else
    fail "Failed to write config/tts.json"
    ERRORS=$((ERRORS + 1))
fi

# ---------------------------------------------------------------------------
# Step 5: File permissions
# ---------------------------------------------------------------------------
header "5. File permissions"

make_executable() {
    local path="$1"
    if [[ -f "$path" ]]; then
        chmod +x "$path"
        ok "chmod +x $(basename "$path")"
    else
        warn "Not found, skipping: $path"
    fi
}

make_executable "$DAEMON_PY"
make_executable "$SPEAK_SH"
make_executable "$CONTROL_SH"
make_executable "$SPEECH_DIR/tts/earcon.sh"
make_executable "$SPEECH_DIR/tts/setup_kokoro.sh"

for hook in "$SPEECH_DIR/hooks/"*.sh "$SPEECH_DIR/hooks/"*.py; do
    [[ -f "$hook" ]] && chmod +x "$hook"
done
ok "Hook scripts marked executable"

# ---------------------------------------------------------------------------
# Step 6: Install hooks into ~/.claude/settings.json
# ---------------------------------------------------------------------------
header "6. Installing Claude Code hooks"

mkdir -p "$HOME/.claude"

python3 - "$SETTINGS_FILE" "$SETTINGS_BAK" "$SPEECH_DIR" <<'PYEOF'
import json, os, sys, shutil

settings_file = sys.argv[1]
settings_bak  = sys.argv[2]
speech_dir    = sys.argv[3]

hooks_to_inject = {
    "PreToolUse": [
        {
            "matcher": "",
            "hooks": [
                {"type": "command", "command": f"{speech_dir}/hooks/pre_tool.sh"},
                {"type": "command", "command": f"{speech_dir}/hooks/open_file.sh"},
            ]
        }
    ],
    "Stop": [
        {
            "matcher": "",
            "hooks": [{"type": "command", "command": f"{speech_dir}/hooks/stop.sh"}]
        }
    ],
    "Notification": [
        {
            "matcher": "",
            "hooks": [{"type": "command", "command": f"{speech_dir}/hooks/notification.sh"}]
        }
    ],
    "PostToolUse": [
        {
            "matcher": "",
            "hooks": [{"type": "command", "command": f"{speech_dir}/hooks/post_tool.sh"}]
        }
    ],
    "PostToolUseFailure": [
        {
            "matcher": "",
            "hooks": [{"type": "command", "command": f"{speech_dir}/hooks/post_tool.sh"}]
        }
    ],
    "UserPromptSubmit": [
        {
            "matcher": "",
            "hooks": [{"type": "command", "command": f"{speech_dir}/hooks/user_prompt.sh"}]
        }
    ],
}

if os.path.exists(settings_file):
    try:
        with open(settings_file) as f:
            settings = json.load(f)
    except (json.JSONDecodeError, OSError):
        settings = {}
else:
    settings = {}

if os.path.exists(settings_file):
    shutil.copy2(settings_file, settings_bak)
    print(f"  Backed up settings to {settings_bak}")

existing_hooks = settings.get("hooks", {})

for event, new_entries in hooks_to_inject.items():
    existing_entries = existing_hooks.get(event, [])
    for new_entry in new_entries:
        new_cmds = {h["command"] for h in new_entry.get("hooks", [])}
        already_present = any(
            new_cmds.issubset({h["command"] for h in e.get("hooks", [])})
            for e in existing_entries
        )
        if not already_present:
            existing_entries.append(new_entry)
    existing_hooks[event] = existing_entries

settings["hooks"] = existing_hooks

with open(settings_file, "w") as f:
    json.dump(settings, f, indent=2)
    f.write("\n")

print("  Hooks written successfully")
PYEOF

if [[ $? -eq 0 ]]; then
    ok "Hooks installed into $SETTINGS_FILE"
else
    fail "Failed to install hooks"
    ERRORS=$((ERRORS + 1))
fi

# ---------------------------------------------------------------------------
# Step 7: Start the TTS daemon
# ---------------------------------------------------------------------------
header "7. Starting TTS daemon"

start_daemon() {
    if [[ -f "$PID_FILE" ]]; then
        local existing_pid
        existing_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$existing_pid" ]] && kill -0 "$existing_pid" 2>/dev/null; then
            # Restart to pick up new config
            kill "$existing_pid" 2>/dev/null || true
            sleep 0.5
        fi
    fi

    if [[ ! -f "$DAEMON_PY" ]]; then
        warn "tts/daemon.py not found — skipping daemon start"
        return 0
    fi

    # Use the Python that has kokoro-onnx when engine=kokoro; otherwise system python3
    local _py="python3"
    for _p in python3.12 python3.11 python3.10 python3; do
        if command -v "$_p" &>/dev/null && "$_p" -c "import kokoro_onnx" 2>/dev/null; then
            _py="$_p"; break
        fi
    done
    "$_py" "$DAEMON_PY" </dev/null >>/tmp/tts_daemon.log 2>&1 &
    local daemon_pid=$!
    sleep 1.2

    if [[ -S /tmp/tts_daemon.sock ]]; then
        ok "Daemon started (pid=$daemon_pid)"
    else
        fail "Daemon failed to start — check /tmp/tts_daemon.log"
        ERRORS=$((ERRORS + 1))
    fi
}

start_daemon

# ---------------------------------------------------------------------------
# Step 8: Test TTS
# ---------------------------------------------------------------------------
header "8. Testing TTS"

test_kokoro() {
    # Find Python that has kokoro-onnx
    local py="python3"
    for p in python3.12 python3.11 python3.10 python3; do
        if command -v "$p" &>/dev/null && "$p" -c "import kokoro_onnx" 2>/dev/null; then
            py="$p"; break
        fi
    done
    "$py" - "$KOKORO_DATA_DIR" <<'PYEOF'
import sys, os, wave, subprocess, tempfile
data_dir     = sys.argv[1]
# Prefer int8 model if present, fall back to full fp32
model = (os.path.join(data_dir, "kokoro-v1.0.int8.onnx")
         if os.path.exists(os.path.join(data_dir, "kokoro-v1.0.int8.onnx"))
         else os.path.join(data_dir, "kokoro-v1.0.onnx"))
voices = os.path.join(data_dir, "voices-v1.0.bin")
try:
    import numpy as np
    from kokoro_onnx import Kokoro
    ko = Kokoro(model, voices)
    samples, sr = ko.create("Claude Code speech narrator is ready.",
                             voice="af_heart", speed=1.1, lang="en-us")
    pcm = (np.clip(samples, -1.0, 1.0) * 32767).astype(np.int16)
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
        path = tmp.name
    with wave.open(path, "w") as wf:
        wf.setnchannels(1); wf.setsampwidth(2)
        wf.setframerate(sr); wf.writeframes(pcm.tobytes())
    subprocess.run(["afplay", path], check=True)
    os.unlink(path)
    print("  ok")
except Exception as e:
    print(f"  fail: {e}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

case "$CHOSEN_ENGINE" in
    kokoro)
        info "Synthesising test phrase with Kokoro (first run may be slow — model loading) ..."
        if test_kokoro; then
            ok "Kokoro test passed — you should have heard the greeting"
        else
            warn "Kokoro test failed — check /tmp/tts_daemon.log for details"
        fi
        ;;
    *)
        TEST_MSG="Claude Code speech narrator is ready"
        if [[ -x "$SPEAK_SH" ]] && [[ -S /tmp/tts_daemon.sock ]]; then
            if "$SPEAK_SH" "$TEST_MSG" 2>/dev/null; then
                ok "TTS test passed — you should hear the greeting"
            else
                warn "speak.sh returned non-zero"
            fi
        elif command -v say &>/dev/null; then
            say -v Samantha -r 180 "$TEST_MSG" 2>/dev/null && \
                ok "TTS test passed via 'say'" || warn "Direct 'say' test failed"
        fi
        ;;
esac

# ---------------------------------------------------------------------------
# Step 9: Install VSCode line-highlight extension
# ---------------------------------------------------------------------------
header "9. Installing VSCode line-highlight extension"

install_vscode_extension() {
    # Locate the 'code' CLI (same search order as open_file.sh)
    local code_bin=""
    for _p in \
        "$(command -v code 2>/dev/null || true)" \
        "/usr/local/bin/code" \
        "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" \
        "/Applications/Visual Studio Code 2.app/Contents/Resources/app/bin/code" \
        "$HOME/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"
    do
        [ -x "$_p" ] && { code_bin="$_p"; break; }
    done

    if [[ -z "$code_bin" ]]; then
        warn "VSCode not found — skipping extension install"
        warn "After installing VSCode, run:  cp -r $SPEECH_DIR/vscode-extension ~/.vscode/extensions/claude-code-speech-0.1.0"
        return 0
    fi

    local ext_src="$SPEECH_DIR/vscode-extension"
    local ext_dst="$HOME/.vscode/extensions/claude-code-speech-0.1.0"

    if [[ ! -d "$ext_src" ]]; then
        warn "vscode-extension/ directory missing — skipping"
        return 0
    fi

    mkdir -p "$ext_dst"
    cp "$ext_src/package.json" "$ext_dst/package.json"
    cp "$ext_src/extension.js" "$ext_dst/extension.js"
    ok "Extension installed to $ext_dst"
    warn "Restart VSCode once to activate the line-highlight extension"
}

install_vscode_extension

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
header "Setup complete"

if [[ $ERRORS -eq 0 ]]; then
    printf "\n${GREEN}${BOLD}All steps succeeded.${RESET}\n\n"
    info "Engine:       $CHOSEN_ENGINE"
    info "Config:       $CONFIG_FILE"
    info "The narrator will speak Claude's reasoning and tool results."
    printf "\n"
    if [[ "$CHOSEN_ENGINE" == "kokoro" ]]; then
        info "To change voice, edit kokoro_voice in config/tts.json"
        info "Voices: af_heart  af_bella  af_aoede  am_adam  bm_george  (and more)"
    fi
    info "To stop the daemon:  $SPEECH_DIR/tts/control.sh stop"
    info "To uninstall:        $SPEECH_DIR/uninstall.sh"
else
    printf "\n${RED}${BOLD}$ERRORS step(s) failed — review output above.${RESET}\n"
    exit 1
fi
