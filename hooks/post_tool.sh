#!/usr/bin/env python3
# PostToolUse / PostToolUseFailure hook.
#
# sentinel mode (default): only speaks for critical failures; still logs session
#                          events (file writes, test results) for the completion summary.
# verbose mode:            narrates test results, grep counts, todo changes + earcons.
# silent mode:             no speech, no earcons; still logs session events.
#
# Session events are written to /tmp/tts_session_events and read by stop.sh
# to build a factual "what actually happened" completion summary:
#   "Edited auth.py, user.py. 47 tests passing. 6 minutes."

import sys
import json
import os
import re
import subprocess
import time

_SPEECH_DIR   = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SPEAK          = os.path.join(_SPEECH_DIR, "tts", "speak.sh")
EARCON         = os.path.join(_SPEECH_DIR, "tts", "earcon.sh")
CONFIG_PATH    = os.path.join(_SPEECH_DIR, "config", "tts.json")
SESSION_LOG    = "/tmp/tts_session_events"


def load_mode() -> str:
    try:
        with open(CONFIG_PATH, encoding="utf-8") as f:
            return json.load(f).get("mode", "sentinel")
    except Exception:
        return "sentinel"


def speak(text: str, urgency: str = "normal"):
    if text and os.path.isfile(SPEAK) and os.access(SPEAK, os.X_OK):
        try:
            subprocess.run([SPEAK, "--urgency", urgency, text], check=False, timeout=5)
        except Exception:
            pass


def earcon(kind: str):
    if os.path.isfile(EARCON) and os.access(EARCON, os.X_OK):
        try:
            subprocess.Popen([EARCON, kind])
        except Exception:
            pass


def log_session(entry: dict):
    """Append a session event for the completion summary in stop.sh."""
    try:
        entry["ts"] = int(time.time())
        with open(SESSION_LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")
    except Exception:
        pass


# ---------------------------------------------------------------------------
# Bash narration
# ---------------------------------------------------------------------------

def _extract_test_counts(combined: str) -> tuple[int, int]:
    """Return (passed, failed) test counts from command output."""
    passed = failed = 0
    for pattern in [r'(\d+)\s+passing', r'(\d+)\s+passed',
                    r'Tests?:.*?(\d+)\s+passed']:
        m = re.search(pattern, combined, re.I)
        if m:
            passed = int(m.group(1))
            break
    for pattern in [r'(\d+)\s+failing', r'(\d+)\s+failed',
                    r'Tests?:.*?(\d+)\s+failed']:
        m = re.search(pattern, combined, re.I)
        if m:
            failed = int(m.group(1))
            break
    return passed, failed


def narrate_bash_sentinel(tool_response: dict, is_failure: bool) -> tuple[str | None, str]:
    """In sentinel mode: only return something for real failures with meaningful stderr."""
    stderr      = (tool_response.get("stderr") or "").strip()
    interrupted = tool_response.get("interrupted", False)

    if interrupted:
        return "Command interrupted.", "error"

    # Log test results regardless of mode (used for completion summary)
    stdout   = (tool_response.get("stdout") or "").strip()
    combined = stdout + "\n" + stderr
    passed, failed = _extract_test_counts(combined)
    if passed or failed:
        log_session({"t": "test", "pass": passed, "fail": failed})

    if is_failure and stderr:
        first = stderr.split("\n")[0][:80].strip()
        if re.search(r'\berror\b|command not found|no such file|permission denied|failed|exception',
                     first, re.I):
            clean = re.sub(r'^(?:error|warning):\s*', '', first, flags=re.I)
            msg = f"Error: {clean}" if clean else "Command failed."
            log_session({"t": "error", "msg": msg[:80]})
            return msg, "error"

    return None, "normal"


def narrate_bash_verbose(tool_response: dict, is_failure: bool) -> tuple[str | None, str]:
    """In verbose mode: parse test results, errors, and log session events."""
    stdout      = (tool_response.get("stdout") or "").strip()
    stderr      = (tool_response.get("stderr") or "").strip()
    interrupted = tool_response.get("interrupted", False)

    if interrupted:
        return "Command interrupted.", "error"

    if is_failure:
        first = stderr.split("\n")[0][:70].strip() if stderr else ""
        msg = (f"Command failed. {first}" if first else "Command failed.")
        log_session({"t": "error", "msg": msg[:80]})
        return msg, "error"

    combined = stdout + "\n" + stderr
    passed, failed = _extract_test_counts(combined)

    if passed or failed:
        log_session({"t": "test", "pass": passed, "fail": failed})
        if failed == 0:
            s = "s" if passed != 1 else ""
            return f"Tests passed. {passed} test{s}.", "normal"
        elif passed == 0:
            s = "s" if failed != 1 else ""
            return f"All {failed} test{s} failed.", "error"
        else:
            sf = "s" if failed != 1 else ""
            return f"{failed} test{sf} failed, {passed} passed.", "error"

    if stderr and not stdout:
        first = stderr.split("\n")[0][:70].strip()
        if re.search(r'\berror\b|command not found|no such file|permission denied|failed',
                     first, re.I):
            clean = re.sub(r'^(?:error|warning):\s*', '', first, flags=re.I)
            msg = (f"Error: {clean}" if clean else "Command failed.")
            log_session({"t": "error", "msg": msg[:80]})
            return msg, "error"

    return None, "normal"


# ---------------------------------------------------------------------------
# Grep / Todo (verbose only)
# ---------------------------------------------------------------------------

def narrate_grep(tool_response: dict) -> str | None:
    filenames = tool_response.get("filenames") or []
    num_files = tool_response.get("numFiles", len(filenames))
    num_lines = tool_response.get("numLines", 0)
    if num_files == 0:
        return "No matches found."
    if num_lines:
        sl = "es" if num_lines != 1 else ""
        sf = "s"  if num_files != 1 else ""
        return f"Found {num_lines} match{sl} in {num_files} file{sf}."
    sf = "s" if num_files != 1 else ""
    return f"Found {num_files} file{sf} with matches."


def narrate_todo(tool_response: dict) -> str | None:
    old_map   = {t.get("content", ""): t.get("status")
                 for t in (tool_response.get("oldTodos") or [])}
    new_todos = tool_response.get("newTodos") or []
    completed = [t for t in new_todos
                 if t.get("status") == "completed"
                 and old_map.get(t.get("content", "")) != "completed"]
    started   = [t for t in new_todos
                 if t.get("status") == "in_progress"
                 and old_map.get(t.get("content", "")) != "in_progress"]
    added     = [t for t in new_todos if t.get("content", "") not in old_map]
    parts = []
    if completed:
        if len(completed) == 1:
            parts.append(f"Done: {completed[0].get('content', 'task')[:50]}.")
        else:
            parts.append(f"Completed {len(completed)} tasks.")
    if started and not completed:
        parts.append(f"Now working on: {started[0].get('content', 'task')[:50]}.")
    if not parts and added:
        s = "s" if len(added) != 1 else ""
        parts.append(f"Added {len(added)} task{s} to the list.")
    return " ".join(parts) if parts else None


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main():
    try:
        data = json.loads(sys.stdin.read())
    except Exception:
        sys.exit(0)

    mode       = load_mode()
    tool_name  = data.get("tool_name", "")
    tool_input = data.get("tool_input") or {}
    tool_resp  = data.get("tool_response") or {}
    event      = data.get("hook_event_name", "PostToolUse")
    is_failure = (event == "PostToolUseFailure")

    msg     = None
    urgency = "normal"

    if tool_name == "Bash":
        if mode == "sentinel":
            msg, urgency = narrate_bash_sentinel(tool_resp, is_failure)
        elif mode != "silent":
            msg, urgency = narrate_bash_verbose(tool_resp, is_failure)
        else:
            # silent mode: still log test results for session summary
            stdout   = (tool_resp.get("stdout") or "").strip()
            stderr   = (tool_resp.get("stderr") or "").strip()
            passed, failed = _extract_test_counts(stdout + "\n" + stderr)
            if passed or failed:
                log_session({"t": "test", "pass": passed, "fail": failed})

    elif tool_name in ("Write", "Edit", "NotebookEdit"):
        # Log every file write for the session summary (all modes)
        file_path = tool_input.get("file_path", "")
        if file_path:
            log_session({"t": "write", "f": os.path.basename(file_path)})
        # Earcon confirms write — fires in sentinel + verbose (not silent)
        if mode != "silent":
            earcon("write")

    elif tool_name == "Grep" and mode == "verbose":
        msg     = narrate_grep(tool_resp)
        urgency = "low"

    elif tool_name == "TodoWrite" and mode == "verbose":
        msg     = narrate_todo(tool_resp)
        urgency = "low"

    if msg:
        speak(msg, urgency)


if __name__ == "__main__":
    main()
