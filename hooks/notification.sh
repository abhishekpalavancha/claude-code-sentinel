#!/usr/bin/env bash
# Notification hook for Claude Code.

SPEECH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEAK="$SPEECH_DIR/tts/speak.sh"
NOTIF_HASH="/tmp/tts_last_notification_hash"

INPUT="$(cat)"
MESSAGE="$(printf '%s' "$INPUT" | jq -r '.message // empty' 2>/dev/null)"
[ -z "$MESSAGE" ] && exit 0

# Truncate to a reasonable spoken length
MESSAGE="${MESSAGE:0:150}"

# Dedup: skip if this exact message was the last notification spoken
H="$(printf '%s' "$MESSAGE" | python3 -c \
    'import sys,hashlib; print(hashlib.md5(sys.stdin.read().encode()).hexdigest())' \
    2>/dev/null)"
if [ -n "$H" ]; then
    LAST_H="$(cat "$NOTIF_HASH" 2>/dev/null || true)"
    [ "$H" = "$LAST_H" ] && exit 0
    printf '%s' "$H" > "$NOTIF_HASH"
fi

[ -x "$SPEAK" ] && "$SPEAK" "$MESSAGE" 2>/dev/null || true
exit 0
