#!/usr/bin/env bash
# UserPromptSubmit hook: reset state for the new turn.
#
#  - Records turn start time → used by stop.sh to compute task duration
#  - Clears session event log → fresh slate for the new task's file/test tracking
#  - Clears TTS queue → no stale speech from previous turn bleeds through

SOCKET="/tmp/tts_daemon.sock"

# Record turn start time (epoch seconds) for duration tracking
printf '%s' "$(date +%s)" > /tmp/tts_turn_start 2>/dev/null || true

# Clear session events from previous turn
: > /tmp/tts_session_events 2>/dev/null || true

# Tell daemon to drain queue and reset heartbeat timer
if [[ -S "$SOCKET" ]]; then
    printf '{"cmd":"clear"}\n' | nc -U "$SOCKET" 2>/dev/null || true
fi

exit 0
