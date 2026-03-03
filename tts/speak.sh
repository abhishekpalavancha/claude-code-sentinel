#!/usr/bin/env bash
# speak.sh — send text to the TTS daemon, starting it if necessary.
# Usage:
#   speak.sh [--urgency error|normal|low] "some text"
#   echo "some text" | speak.sh [--urgency error|normal|low]

set -euo pipefail

SPEECH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOCKET="/tmp/tts_daemon.sock"
DAEMON="$SPEECH_DIR/tts/daemon.py"

# Prefer a Python that has kokoro-onnx installed; fall back to system python3
_find_python() {
    for py in python3.12 python3.11 python3.10 python3; do
        if command -v "$py" &>/dev/null && "$py" -c "import kokoro_onnx" 2>/dev/null; then
            echo "$py"; return
        fi
    done
    for py in python3.12 python3.11 python3.10 python3; do
        if command -v "$py" &>/dev/null; then echo "$py"; return; fi
    done
    echo "python3"
}

# ---------------------------------------------------------------------------
# Parse --urgency flag (optional, defaults to "normal")
# ---------------------------------------------------------------------------
URGENCY="normal"
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --urgency)
            URGENCY="$2"
            shift 2
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done
set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

# ---------------------------------------------------------------------------
# Gather text (argument or stdin)
# ---------------------------------------------------------------------------
if [[ $# -ge 1 ]]; then
    TEXT="$*"
elif [[ ! -t 0 ]]; then
    TEXT="$(cat)"
else
    echo "Usage: speak.sh [--urgency LEVEL] \"text\"  OR  echo \"text\" | speak.sh" >&2
    exit 1
fi

if [[ -z "$TEXT" ]]; then
    exit 0
fi

# ---------------------------------------------------------------------------
# Ensure daemon is running
# ---------------------------------------------------------------------------
start_daemon() {
    local py
    py="$(_find_python)"
    "$py" "$DAEMON" </dev/null >>/tmp/tts_daemon.log 2>&1 &
    # Wait up to 3 s for the socket to appear
    local i
    for i in $(seq 1 30); do
        [[ -S "$SOCKET" ]] && return 0
        sleep 0.1
    done
    return 1
}

if [[ ! -S "$SOCKET" ]]; then
    echo "[speak.sh] Daemon not running, starting..." >&2
    if ! start_daemon; then
        echo "[speak.sh] Could not start daemon, falling back to say" >&2
        say "$TEXT"
        exit 0
    fi
fi

# ---------------------------------------------------------------------------
# Send to daemon (with fallback)
# ---------------------------------------------------------------------------
PAYLOAD="$(jq -cn --arg text "$TEXT" --arg urgency "$URGENCY" \
    '{"cmd":"speak","text":$text,"urgency":$urgency}')"

if ! printf '%s\n' "$PAYLOAD" | nc -U "$SOCKET" 2>/dev/null; then
    echo "[speak.sh] Socket send failed, falling back to say" >&2
    say "$TEXT"
fi
