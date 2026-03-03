#!/usr/bin/env bash
# PreToolUse hook.
#
# sentinel mode (default): only speaks for destructive commands.
# verbose mode:            narrates reasoning + tool announcements (original behaviour).
# silent mode:             no speech ever.

SPEECH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEAK="$SPEECH_DIR/tts/speak.sh"
EARCON="$SPEECH_DIR/tts/earcon.sh"
EXTRACT="$SPEECH_DIR/hooks/extract_reasoning.py"
CONFIG="$SPEECH_DIR/config/tts.json"
LAST_HASH="/tmp/tts_last_assistant_hash"

INPUT="$(cat)"
TOOL_NAME="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)"
TRANSCRIPT="$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)"
COMMAND="$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)"

[ -z "$TOOL_NAME" ] && exit 0

# Read mode once (cheap JSON parse)
MODE="$(python3 -c "
import json, sys
try:
    d = json.load(open('$CONFIG'))
    print(d.get('mode', 'sentinel'))
except Exception:
    print('sentinel')
" 2>/dev/null || echo "sentinel")"

# ---------------------------------------------------------------------------
# Silent mode — nothing to do
# ---------------------------------------------------------------------------
[ "$MODE" = "silent" ] && exit 0

# ---------------------------------------------------------------------------
# Destructive command warning — fires in ALL non-silent modes, highest priority.
# Detects: rm -rf, git push --force, git reset --hard, DROP TABLE, kill -9, etc.
# ---------------------------------------------------------------------------
if [ "$TOOL_NAME" = "Bash" ] && [ -n "$COMMAND" ]; then
    if printf '%s' "$COMMAND" | grep -qiE \
        'rm[[:space:]]+-[rRfF]+|rm[[:space:]]+--force|rm[[:space:]]+--recursive|rm[[:space:]]+-[^ ]*[rRfF]|git[[:space:]]+push[[:space:]].*--force|git[[:space:]]+push[[:space:]]+-f([[:space:]]|$)|git[[:space:]]+push[[:space:]].*[[:space:]]-f([[:space:]]|$)|git[[:space:]]+reset[[:space:]]+--hard|git[[:space:]]+checkout[[:space:]]+--[[:space:]]|DROP[[:space:]]+TABLE|TRUNCATE[[:space:]]+(TABLE[[:space:]]+)?\w|DELETE[[:space:]]+FROM[[:space:]]+\w+[[:space:]]*(;|WHERE|$)|pkill|kill[[:space:]]+-9'; then
        [ -x "$SPEAK" ] && "$SPEAK" --urgency error "Warning: destructive command." 2>/dev/null || true
    fi
fi

# ---------------------------------------------------------------------------
# Sentinel mode — only destructive commands above; skip all further narration
# ---------------------------------------------------------------------------
[ "$MODE" = "sentinel" ] && exit 0

# ---------------------------------------------------------------------------
# Verbose mode — narrate reasoning + tool calls (original behaviour below)
# ---------------------------------------------------------------------------

SPOKE=0
if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] && [ -f "$EXTRACT" ]; then
    REASONING="$(python3 "$EXTRACT" "$TRANSCRIPT" "$LAST_HASH" 2>/dev/null)"
    if [ -n "$REASONING" ] && [ -x "$SPEAK" ]; then
        "$SPEAK" "$REASONING" 2>/dev/null || true
        SPOKE=1
    fi
fi

# Silent tools: no announcement needed (reasoning was hashed above)
case "$TOOL_NAME" in
    Read|Glob|Grep|TodoWrite) exit 0 ;;
esac

[ "$SPOKE" -eq 1 ] && exit 0

# Generic fallback announcements
case "$TOOL_NAME" in
    Write|Edit|NotebookEdit)
        ;;
    Bash)
        CMD_NAME="$(printf '%s' "$COMMAND" | awk '{print $1, $2}' | cut -c-40)"
        [ -x "$SPEAK" ] && "$SPEAK" "Running ${CMD_NAME:-command}." 2>/dev/null || true ;;
    Agent)
        [ -x "$SPEAK" ] && "$SPEAK" "Spinning up a subagent." 2>/dev/null || true ;;
    WebFetch|WebSearch)
        [ -x "$SPEAK" ] && "$SPEAK" "Looking that up." 2>/dev/null || true ;;
esac

exit 0
