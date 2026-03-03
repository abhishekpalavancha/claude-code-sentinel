#!/usr/bin/env bash
# earcon.sh — play a short audio cue without going through the TTS queue.
# Runs afplay directly (non-blocking) for instant feedback with zero latency.
#
# Usage: earcon.sh [write|success|error|urgent|info]
#
# Earcon map:
#   write   — soft tick when a file is being written (Tink)
#   success — pleasant chime for tests passed / command ok (Glass)
#   error   — dissonant tone for errors / test failures (Funk)
#   urgent  — double-pulse Funk: pulse *rate* signals urgency (Edworthy 1991)
#   info    — neutral pop for general awareness (Pop)

TYPE="${1:-info}"

# Double-pulse for urgent: two rapid Funk tones with a 120ms gap.
# Research basis: Edworthy et al. (1991) found that pulse rate — not volume —
# is the primary perceptual cue for alarm urgency. A double-burst at the same
# volume is immediately perceived as more critical than a single tone.
if [[ "$TYPE" == "urgent" ]]; then
    SOUND_FILE="/System/Library/Sounds/Funk.aiff"
    if [[ -f "$SOUND_FILE" ]]; then
        afplay "$SOUND_FILE"          # first pulse (blocks ~0.4s)
        sleep 0.12
        afplay "$SOUND_FILE" &        # second pulse (async, returns immediately)
    fi
    exit 0
fi

case "$TYPE" in
    write)   SOUND="Tink"  ;;
    success) SOUND="Glass" ;;
    error)   SOUND="Funk"  ;;
    *)       SOUND="Pop"   ;;
esac

SOUND_FILE="/System/Library/Sounds/${SOUND}.aiff"

if [[ -f "$SOUND_FILE" ]]; then
    afplay "$SOUND_FILE" &
fi

exit 0
