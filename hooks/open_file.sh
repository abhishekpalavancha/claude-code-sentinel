#!/usr/bin/env bash
# PreToolUse hook: record the line range being read/edited so the VSCode
# extension can highlight it.  Navigation (code -g) is intentionally absent —
# file jumping happens only at the Stop event (final summary) via stop.sh.

INPUT="$(cat)"
TOOL_NAME="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)"

case "$TOOL_NAME" in
    Read|Edit|NotebookEdit) ;;
    *) exit 0 ;;
esac

FILE_PATH="$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // empty' 2>/dev/null)"
[ -z "$FILE_PATH" ] && exit 0
[ -f "$FILE_PATH" ] || exit 0

START_LINE=""
END_LINE=""

case "$TOOL_NAME" in
    Read)
        OFFSET="$(printf '%s' "$INPUT" | jq -r '.tool_input.offset // 0' 2>/dev/null)"
        LIMIT="$(printf '%s' "$INPUT"  | jq -r '.tool_input.limit  // 0' 2>/dev/null)"
        [ "$OFFSET" -gt 0 ] 2>/dev/null && START_LINE="$OFFSET"
        if [ -n "$START_LINE" ] && [ "$LIMIT" -gt 0 ] 2>/dev/null; then
            END_LINE=$(( START_LINE + LIMIT - 1 ))
        fi
        ;;
    Edit|NotebookEdit)
        OLD_STR="$(printf '%s' "$INPUT" | jq -r '.tool_input.old_string // empty' 2>/dev/null)"
        if [ -n "$OLD_STR" ]; then
            SEARCH="$(printf '%s' "$OLD_STR" | awk 'NF{print;exit}')"
            if [ -n "$SEARCH" ]; then
                START_LINE="$(grep -n -F "$SEARCH" "$FILE_PATH" 2>/dev/null | head -1 | cut -d: -f1)"
                if [ -n "$START_LINE" ]; then
                    OLD_LINE_COUNT="$(printf '%s' "$OLD_STR" | wc -l | tr -d ' ')"
                    END_LINE=$(( START_LINE + OLD_LINE_COUNT ))
                fi
            fi
        fi
        ;;
esac

[ -z "$START_LINE" ] || [ -z "$END_LINE" ] && exit 0
[ "$END_LINE" -le "$START_LINE" ] 2>/dev/null && exit 0

# Record range for the extension to highlight (no navigation — just the signal)
printf '%s:%s:%s\n' "$FILE_PATH" "$START_LINE" "$END_LINE" > /tmp/vscode_highlight

exit 0
