#!/usr/bin/env bash
# control.sh — manage the TTS daemon.
# Usage: control.sh {start|stop|status|clear|test-notify}

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPEECH_DIR="$(dirname "$SCRIPT_DIR")"
SOCKET="/tmp/tts_daemon.sock"
PID_FILE="/tmp/tts_daemon.pid"
DAEMON="$SCRIPT_DIR/daemon.py"
CONFIG="$SPEECH_DIR/config/tts.json"

# Prefer a Python that has kokoro-onnx; fall back to system python3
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
PYTHON="$(_find_python)"

# ---------------------------------------------------------------------------
# Auto-generate ntfy_topic if not set
# This ensures phone notifications work out of the box.
# Topic format: claude-<8 random hex chars>  (e.g. claude-a3f7b92e)
# ---------------------------------------------------------------------------
_ensure_ntfy_topic() {
    python3 - <<'PYEOF'
import json, os, secrets, sys

config_path = os.environ.get("SPEECH_CONFIG", "")
if not config_path or not os.path.isfile(config_path):
    sys.exit(0)

try:
    with open(config_path, encoding="utf-8") as f:
        cfg = json.load(f)
except Exception:
    sys.exit(0)

if cfg.get("ntfy_topic", "").strip():
    sys.exit(0)  # already set

# Generate a unique random topic (hard to guess, no account needed)
topic = "claude-" + secrets.token_hex(4)
cfg["ntfy_topic"] = topic

# Write back preserving formatting as much as possible
try:
    with open(config_path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
    print(topic)
except Exception as e:
    print(f"# could not save: {e}", file=__import__("sys").stderr)
PYEOF
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

send_cmd() {
    local payload="$1"
    if [[ ! -S "$SOCKET" ]]; then
        echo "Daemon is not running." >&2
        return 1
    fi
    printf '%s\n' "$payload" | nc -U "$SOCKET" 2>/dev/null
}

daemon_pid() {
    [[ -f "$PID_FILE" ]] && cat "$PID_FILE" || echo ""
}

is_running() {
    local pid
    pid="$(daemon_pid)"
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

_read_config_key() {
    local key="$1"
    python3 -c "
import json, sys
try:
    d = json.load(open('$CONFIG'))
    print(d.get('$key', ''))
except Exception:
    print('')
" 2>/dev/null || echo ""
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

cmd_start() {
    if is_running; then
        echo "Daemon is already running (pid=$(daemon_pid))."
        return 0
    fi

    # Ensure phone notifications are ready to fire
    local new_topic
    new_topic="$(SPEECH_CONFIG="$CONFIG" _ensure_ntfy_topic 2>/dev/null || true)"
    if [[ -n "$new_topic" ]]; then
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Phone notifications auto-configured!"
        echo "  Topic: $new_topic"
        echo ""
        echo "  Subscribe (pick one):"
        echo "    App:  ntfy.sh → + → topic: $new_topic"
        echo "    Web:  https://ntfy.sh/$new_topic"
        echo "    CLI:  curl -s https://ntfy.sh/$new_topic/json | jq"
        echo ""
        echo "  You'll get a push notification when Claude finishes."
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
    fi

    echo "Starting TTS daemon..."
    "$PYTHON" "$DAEMON" </dev/null >>/tmp/tts_daemon.log 2>&1 &
    local i
    for i in $(seq 1 30); do
        [[ -S "$SOCKET" ]] && { echo "Daemon started (pid=$(daemon_pid))."; return 0; }
        sleep 0.1
    done
    echo "Daemon did not start in time. Check /tmp/tts_daemon.log" >&2
    return 1
}

cmd_stop() {
    if ! is_running; then
        echo "Daemon is not running."
        return 0
    fi
    echo "Stopping TTS daemon..."
    send_cmd '{"cmd":"stop"}' || true
    local i
    for i in $(seq 1 20); do
        is_running || { echo "Daemon stopped."; return 0; }
        sleep 0.1
    done
    local pid
    pid="$(daemon_pid)"
    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        echo "Sent SIGTERM to pid $pid."
    fi
}

cmd_status() {
    local mode ntfy_topic
    mode="$(_read_config_key mode)"
    ntfy_topic="$(_read_config_key ntfy_topic)"

    echo ""
    if is_running; then
        echo "  ● Daemon running  (pid=$(daemon_pid))"
        local reply
        reply="$(send_cmd '{"cmd":"ping"}' 2>/dev/null || true)"
        [[ "$reply" == *'"ok"'* ]] && echo "  ● Socket responsive" || echo "  ✗ Socket not responding"
    else
        echo "  ✗ Daemon NOT running  (run: tts/control.sh start)"
    fi

    echo "  ● Mode: ${mode:-sentinel}"

    if [[ -n "$ntfy_topic" ]]; then
        echo "  ● Phone push: ntfy.sh/$ntfy_topic"
    else
        echo "  ○ Phone push: disabled  (run: tts/control.sh start to auto-configure)"
    fi
    echo ""
}

cmd_clear() {
    echo "Clearing speech queue..."
    if ! send_cmd '{"cmd":"clear"}'; then
        echo "Failed to reach daemon." >&2
        return 1
    fi
    echo "Queue cleared."
}

cmd_test_notify() {
    # Send a test notification through the daemon to verify desktop + phone are working.
    local ntfy_topic
    ntfy_topic="$(_read_config_key ntfy_topic)"

    if ! is_running; then
        echo "Daemon is not running. Start it first: tts/control.sh start" >&2
        return 1
    fi

    echo "Sending test notification..."
    local body="Claude Code speech is installed and working."
    send_cmd "{\"cmd\":\"notify\",\"title\":\"Claude Code: Test ✓\",\"body\":\"$body\",\"priority\":\"default\"}" || true
    # Also speak it so you can confirm audio works
    send_cmd "{\"cmd\":\"speak\",\"text\":\"Test complete. Desktop and phone notifications are active.\",\"urgency\":\"completion\"}" || true

    echo "Sent! Check:"
    echo "  Desktop: macOS notification centre"
    if [[ -n "$ntfy_topic" ]]; then
        echo "  Phone:   ntfy.sh/$ntfy_topic  (subscribe in ntfy app)"
    else
        echo "  Phone:   not configured yet  (run: tts/control.sh start)"
    fi
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

case "${1:-}" in
    start)        cmd_start        ;;
    stop)         cmd_stop         ;;
    status)       cmd_status       ;;
    clear)        cmd_clear        ;;
    test-notify)  cmd_test_notify  ;;
    *)
        echo "Usage: control.sh {start|stop|status|clear|test-notify}" >&2
        exit 1
        ;;
esac
