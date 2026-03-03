#!/usr/bin/env bash
# uninstall.sh - Remove Claude Code Speech Narrator hooks and stop the daemon.
# Restores ~/.claude/settings.json from backup if one exists,
# otherwise surgically removes only the hooks this project installed.

set -euo pipefail

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SPEECH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETTINGS_FILE="$HOME/.claude/settings.json"
SETTINGS_BAK="$HOME/.claude/settings.json.bak"
PID_FILE="/tmp/tts_daemon.pid"
SOCKET_FILE="/tmp/tts_daemon.sock"

# ---------------------------------------------------------------------------
# Colour helpers
# ---------------------------------------------------------------------------
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
RESET='\033[0m'

ok()     { printf "${GREEN}  ✓ %s${RESET}\n" "$*"; }
fail()   { printf "${RED}  ✗ %s${RESET}\n" "$*"; }
warn()   { printf "${YELLOW}  ⚠ %s${RESET}\n" "$*"; }
info()   { printf "  %s\n" "$*"; }
header() { printf "\n${BOLD}%s${RESET}\n" "$*"; }

ERRORS=0

# ---------------------------------------------------------------------------
# Step 1: Stop the TTS daemon
# ---------------------------------------------------------------------------
header "1. Stopping TTS daemon"

CONTROL_SH="$SPEECH_DIR/tts/control.sh"

stop_daemon() {
    # Try control.sh first (cleanest path)
    if [[ -x "$CONTROL_SH" ]]; then
        if "$CONTROL_SH" stop 2>/dev/null; then
            ok "Daemon stopped via control.sh"
            return 0
        fi
    fi

    # Fall back to PID file
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null && ok "Daemon stopped (pid=$pid)" || {
                fail "Could not kill daemon pid=$pid"
                ERRORS=$((ERRORS + 1))
            }
        else
            warn "PID file exists but process is not running"
        fi
        rm -f "$PID_FILE"
    else
        info "Daemon was not running"
    fi

    # Clean up stale socket
    if [[ -S "$SOCKET_FILE" ]]; then
        rm -f "$SOCKET_FILE"
        info "Removed stale socket $SOCKET_FILE"
    fi
}

stop_daemon

# ---------------------------------------------------------------------------
# Step 2: Remove hooks from ~/.claude/settings.json
# ---------------------------------------------------------------------------
header "2. Removing hooks from settings.json"

if [[ ! -f "$SETTINGS_FILE" ]]; then
    warn "~/.claude/settings.json not found — nothing to remove"
else
    if [[ -f "$SETTINGS_BAK" ]]; then
        # Restore from backup (simplest, safest option)
        cp "$SETTINGS_BAK" "$SETTINGS_FILE"
        ok "Restored settings.json from backup ($SETTINGS_BAK)"
    else
        # No backup: surgically remove only the hook entries this project added.
        python3 - "$SETTINGS_FILE" "$SPEECH_DIR" <<'PYEOF'
import json, sys, os

settings_file = sys.argv[1]
speech_dir    = sys.argv[2]

# The commands this project installs
our_commands = {
    f"{speech_dir}/hooks/pre_tool.sh",
    f"{speech_dir}/hooks/stop.sh",
    f"{speech_dir}/hooks/notification.sh",
}

try:
    with open(settings_file) as f:
        settings = json.load(f)
except (json.JSONDecodeError, OSError) as e:
    print(f"  Could not read settings.json: {e}", file=sys.stderr)
    sys.exit(1)

hooks = settings.get("hooks", {})
changed = False

for event in list(hooks.keys()):
    original_entries = hooks[event]
    kept_entries = []
    for entry in original_entries:
        # Keep this entry if NONE of its commands belong to us
        entry_cmds = {h.get("command", "") for h in entry.get("hooks", [])}
        if entry_cmds.isdisjoint(our_commands):
            kept_entries.append(entry)
        else:
            changed = True

    if kept_entries:
        hooks[event] = kept_entries
    else:
        del hooks[event]
        changed = True

if not hooks:
    # Remove the hooks key entirely if empty
    settings.pop("hooks", None)
    changed = True
else:
    settings["hooks"] = hooks

if changed:
    with open(settings_file, "w") as f:
        json.dump(settings, f, indent=2)
        f.write("\n")
    print("  Hooks removed from settings.json")
else:
    print("  No matching hooks found in settings.json")
PYEOF

        if [[ $? -eq 0 ]]; then
            ok "settings.json updated (our hooks removed)"
        else
            fail "Failed to update settings.json"
            ERRORS=$((ERRORS + 1))
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Step 3: Remove backup file
# ---------------------------------------------------------------------------
header "3. Cleaning up"

if [[ -f "$SETTINGS_BAK" ]]; then
    rm -f "$SETTINGS_BAK"
    ok "Removed settings backup ($SETTINGS_BAK)"
else
    info "No settings backup to remove"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
header "Uninstall complete"

if [[ $ERRORS -eq 0 ]]; then
    printf "\n${GREEN}${BOLD}Speech narrator removed successfully.${RESET}\n"
    info "Claude Code hooks are no longer active."
    info "The speech files in $SPEECH_DIR have not been deleted."
    info "To reinstall at any time: $SPEECH_DIR/setup.sh"
else
    printf "\n${RED}${BOLD}$ERRORS step(s) failed — review output above.${RESET}\n"
    exit 1
fi
