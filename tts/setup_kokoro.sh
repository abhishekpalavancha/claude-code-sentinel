#!/usr/bin/env bash
# setup_kokoro.sh — install Kokoro-ONNX and download model files.
#
# Kokoro-82M is a high-quality open-source TTS engine ranked #1 on the
# TTS Spaces Arena (2025). It runs fully on-device (no API keys needed).
#
# Usage:
#   ./tts/setup_kokoro.sh              # FP32 model (~310 MB, best quality)
#   ./tts/setup_kokoro.sh --quantized  # INT8 model (~88 MB, good quality)
#
# After running, set  "engine": "kokoro"  in config/tts.json to activate.

set -euo pipefail

SPEECH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="$SPEECH_DIR/config/tts.json"
DATA_DIR="${HOME}/.local/share/kokoro"

# kokoro-onnx 0.5+ uses files from GitHub releases (not HuggingFace individual voices)
GH_RELEASE="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0"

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

# ---------------------------------------------------------------------------
# Parse flags
# ---------------------------------------------------------------------------
USE_QUANTISED=0
for arg in "$@"; do
    case "$arg" in
        --quantized|--quantised|-q) USE_QUANTISED=1 ;;
    esac
done

if [[ $USE_QUANTISED -eq 1 ]]; then
    MODEL_FILE="kokoro-v1.0.int8.onnx"
    info "Using INT8 quantised model (~88 MB, slightly lower quality)"
else
    MODEL_FILE="kokoro-v1.0.onnx"
    info "Using FP32 model (~310 MB, best quality)"
fi

# ---------------------------------------------------------------------------
# Step 1: Install kokoro-onnx Python package
# ---------------------------------------------------------------------------
header "1. Installing kokoro-onnx"

# Find a suitable Python (kokoro-onnx 0.5+ needs numpy>=2.x, Anaconda 3.9 won't work)
KOKORO_PY=""
for py in python3.12 python3.11 python3.10 python3; do
    if ! command -v "$py" &>/dev/null; then continue; fi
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
done

if [[ -z "$KOKORO_PY" ]]; then
    fail "Could not install kokoro-onnx. Try: brew install python@3.11 && python3.11 -m pip install kokoro-onnx"
    exit 1
fi

# ---------------------------------------------------------------------------
# Step 2: Download model files from kokoro-onnx GitHub releases
# ---------------------------------------------------------------------------
header "2. Downloading model files to ${DATA_DIR}"

mkdir -p "$DATA_DIR"

download() {
    local url="$1"
    local dest="$2"
    local label="$3"

    if [[ -f "$dest" ]]; then
        ok "${label} already present — skipping download"
        return 0
    fi

    info "Downloading ${label} …"
    local tmp="${dest}.tmp"

    # curl uses the macOS system keychain — avoids SSL_CERTIFICATE_VERIFY_FAILED
    # that Python's urllib raises on Anaconda/Python.org installs.
    if command -v curl &>/dev/null; then
        curl -fSL --progress-bar -o "$tmp" "$url" 2>&1
        local rc=$?
    else
        "$KOKORO_PY" - "$url" "$tmp" <<'PYEOF'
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
        return 1
    fi
}

# Model (FP32 or INT8 quantised)
download \
    "${GH_RELEASE}/${MODEL_FILE}" \
    "${DATA_DIR}/${MODEL_FILE}" \
    "Kokoro model (${MODEL_FILE})"

# Voices bundle (single file containing all voices — used by kokoro-onnx 0.5+)
download \
    "${GH_RELEASE}/voices-v1.0.bin" \
    "${DATA_DIR}/voices-v1.0.bin" \
    "Kokoro voices bundle (voices-v1.0.bin)"

# ---------------------------------------------------------------------------
# Step 3: Update config/tts.json
# ---------------------------------------------------------------------------
header "3. Updating config/tts.json"

"$KOKORO_PY" - "$CONFIG_FILE" "$DATA_DIR" "$MODEL_FILE" <<'PYEOF'
import json, os, sys

cfg_path   = sys.argv[1]
data_dir   = sys.argv[2]
model_file = sys.argv[3]

cfg = {}
if os.path.exists(cfg_path):
    try:
        with open(cfg_path) as f:
            cfg = json.load(f)
    except Exception:
        pass

cfg["engine"]               = "kokoro"
cfg["kokoro_data_dir"]      = data_dir
cfg["kokoro_model"]         = os.path.join(data_dir, model_file)
cfg["kokoro_voices_bundle"] = os.path.join(data_dir, "voices-v1.0.bin")
cfg.setdefault("kokoro_voice",  "af_heart")
cfg.setdefault("kokoro_speed",  1.1)
cfg.setdefault("kokoro_lang",   "en-us")

os.makedirs(os.path.dirname(cfg_path), exist_ok=True)
with open(cfg_path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
print("  config/tts.json updated")
PYEOF

ok "engine set to \"kokoro\""

# ---------------------------------------------------------------------------
# Step 4: Quick synthesis test
# ---------------------------------------------------------------------------
header "4. Testing Kokoro synthesis"

"$KOKORO_PY" - "$DATA_DIR" "$MODEL_FILE" <<'PYEOF'
import sys, os, wave, subprocess, tempfile

data_dir   = sys.argv[1]
model_file = sys.argv[2]
model      = os.path.join(data_dir, model_file)
voices     = os.path.join(data_dir, "voices-v1.0.bin")

try:
    import numpy as np
    from kokoro_onnx import Kokoro
    ko = Kokoro(model, voices)
    samples, sr = ko.create("Kokoro is ready.", voice="af_heart", speed=1.1, lang="en-us")
    pcm = (np.clip(samples, -1.0, 1.0) * 32767).astype(np.int16)
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
        tmp_path = tmp.name
    with wave.open(tmp_path, "w") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm.tobytes())
    subprocess.run(["afplay", tmp_path], check=True)
    os.unlink(tmp_path)
    print("  ✓ Synthesis test passed — you should have heard 'Kokoro is ready.'")
except Exception as e:
    print(f"  ✗ Synthesis test failed: {e}", file=sys.stderr)
    sys.exit(1)
PYEOF

# ---------------------------------------------------------------------------
# Step 5: Restart daemon if running
# ---------------------------------------------------------------------------
header "5. Restarting TTS daemon"

PID_FILE="/tmp/tts_daemon.pid"
DAEMON_PY="$SPEECH_DIR/tts/daemon.py"

if [[ -f "$PID_FILE" ]]; then
    OLD_PID="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
        kill "$OLD_PID" 2>/dev/null || true
        sleep 0.5
        ok "Old daemon (pid=$OLD_PID) stopped"
    fi
fi

"$KOKORO_PY" "$DAEMON_PY" </dev/null >>/tmp/tts_daemon.log 2>&1 &
sleep 1.5
if [[ -S /tmp/tts_daemon.sock ]]; then
    NEW_PID="$(cat /tmp/tts_daemon.pid 2>/dev/null || true)"
    ok "Daemon restarted (pid=${NEW_PID})"
else
    warn "Daemon did not start — check /tmp/tts_daemon.log"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
printf "\n${GREEN}${BOLD}Kokoro setup complete.${RESET}\n"
info "Engine is now set to 'kokoro' in config/tts.json."
info ""
info "Available voices (set kokoro_voice in config/tts.json):"
info "  af_heart  af_bella  af_aoede  af_jessica  af_nova  af_alloy  (female, American)"
info "  am_adam   am_michael  am_puck  am_echo                        (male, American)"
info "  bf_emma   bf_alice   bf_isabella                              (female, British)"
info "  bm_george bm_lewis   bm_daniel                               (male, British)"
info ""
info "To revert to macOS say:  set \"engine\": \"say\" in config/tts.json"
