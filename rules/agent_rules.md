# Agent Rules: Claude Code Speech Narrator

These rules apply to any AI agent working on this codebase.
Follow them without exception unless the user explicitly overrides them.

---

## Architecture Decisions

### Why a Unix Socket Daemon?

The TTS daemon (`tts/daemon.py`) runs as a persistent background process and
accepts connections over a Unix domain socket (`/tmp/tts_daemon.sock`).

Rationale:
- Claude Code hooks fire frequently and must return quickly. Forking a new
  `say` process per hook invocation causes audible queuing artifacts and
  slows hook execution.
- The daemon serialises speech into a queue. New requests are enqueued and
  immediately acknowledged so the hook exits fast.
- Unix sockets avoid TCP overhead and port conflicts. Permissions are set to
  0o600 (owner-only) so other users on the machine cannot inject speech.
- The daemon owns the single `say` subprocess at any time; `clear` kills it
  and drains the queue so stale speech doesn't pile up.

### Why macOS `say`?

- Available on every macOS installation — zero dependencies.
- Supports multiple named voices and a rate parameter; Samantha at 180 wpm
  sounds natural for narration.
- The architecture keeps the engine behind a `_build_cmd()` method in
  `Speaker`, making it trivial to swap in an OpenAI TTS call later.
- Do NOT add ffmpeg, sox, or any audio-processing dependency unless there is
  a hard user requirement. Keep it native.

### Why `speak.sh` as a thin wrapper?

Hook scripts should not contain socket-communication logic. `speak.sh` is the
single stable interface: `speak.sh "text"`. Hooks call it; they don't know
about JSON, sockets, or daemon internals. This makes hooks easy to test in
isolation.

---

## Key File Paths and Their Purposes

| Path | Purpose |
|------|---------|
| `config/tts.json` | Runtime config. Loaded by daemon on start. Edit here to change voice/rate. |
| `tts/daemon.py` | The background speech daemon. Manages queue, socket server, and `say` subprocess. |
| `tts/speak.sh` | CLI wrapper. Sends `{"cmd":"speak","text":"..."}` to the daemon socket. |
| `tts/control.sh` | Admin commands: `start`, `stop`, `restart`, `status`, `clear`. |
| `hooks/pre_tool.sh` | PreToolUse hook. Converts tool name + inputs into a short spoken phrase. |
| `hooks/stop.sh` | Stop hook. Fires when Claude finishes a turn; speaks the response summary. |
| `hooks/notification.sh` | Notification hook. Speaks Claude's notification messages. |
| `setup.sh` | One-shot installer. Idempotent. Merges hooks into `~/.claude/settings.json`. |
| `uninstall.sh` | Clean removal. Stops daemon and restores `~/.claude/settings.json`. |
| `rules/agent_rules.md` | This file. Agent self-governance rules. |
| `/tmp/tts_daemon.sock` | Unix socket (runtime, not committed). |
| `/tmp/tts_daemon.pid` | Daemon PID file (runtime, not committed). |
| `/tmp/tts_daemon.log` | Daemon log (runtime, not committed). |

---

## How to Test Changes

### Unit-test the daemon alone

```bash
# Terminal 1: start daemon in foreground with logging to stdout
python3 tts/daemon.py

# Terminal 2: send a speak command manually
echo '{"cmd":"speak","text":"Hello from test"}' | nc -U /tmp/tts_daemon.sock

# Ping health check
echo '{"cmd":"ping"}' | nc -U /tmp/tts_daemon.sock
```

### Test speak.sh

```bash
tts/speak.sh "Testing the speak wrapper"
```

### Test a hook script directly

Hook scripts read JSON from stdin. Feed them synthetic hook payloads:

```bash
# Test pre_tool.sh
echo '{"tool_name":"Read","tool_input":{"file_path":"/tmp/foo.py"}}' \
  | hooks/pre_tool.sh

# Test stop.sh
echo '{"stop_reason":"end_turn","assistant_response":"All done!"}' \
  | hooks/stop.sh
```

### Integration test

1. Run `setup.sh` from a clean state.
2. Open a new Claude Code session.
3. Ask Claude to read a file — you should hear "Reading <filename>".
4. Ask Claude a question — you should hear the response summary at Stop.

### Verify settings merge

After running `setup.sh`, inspect the result:

```bash
python3 -c "import json; d=json.load(open('$HOME/.claude/settings.json')); print(json.dumps(d['hooks'], indent=2))"
```

---

## Common Failure Modes and Fixes

### Daemon not running / speak.sh silently fails

Symptom: no audio, `speak.sh` exits 0 but nothing is spoken.

Fix:
1. Check `/tmp/tts_daemon.log` for errors.
2. Run `tts/control.sh status` to verify the PID file and process.
3. If the socket file exists but the process is dead, remove the stale socket:
   `rm -f /tmp/tts_daemon.sock` then restart: `tts/control.sh start`.

### `say` not found

Only possible if the macOS installation is extremely stripped. Verify:
```bash
which say
```
There is no workaround other than installing Xcode command-line tools.

### Hooks not firing

Symptom: daemon is running but hooks never call `speak.sh`.

Fix:
1. Confirm hooks appear in `~/.claude/settings.json` under the correct event names.
2. Check that `hooks/pre_tool.sh` is executable: `ls -l hooks/pre_tool.sh`.
3. Run the hook manually with a test payload (see "Test a hook script directly" above).
4. Ensure the path in `settings.json` matches the actual absolute path on disk.

### Speech cuts off mid-sentence

Symptom: audio stops before the sentence ends.

Likely cause: `max_chars` truncation. Increase `max_chars` in `config/tts.json`
and restart the daemon (`tts/control.sh restart`). The daemon does NOT hot-reload
config; a restart is required.

### Double-speech / echo effect

Symptom: every phrase is spoken twice.

Likely cause: duplicate hook entries in `settings.json`. Open the file and
remove the duplicate. `setup.sh` is idempotent and will not add a second entry
if the command path is already present.

### `settings.json` corrupted after failed merge

The installer backs up the original to `~/.claude/settings.json.bak` before
writing. To restore:
```bash
cp ~/.claude/settings.json.bak ~/.claude/settings.json
```

---

## How to Extend for New TTS Engines

The engine is isolated in `Speaker._build_cmd()` in `tts/daemon.py`.

Steps to add a new engine (e.g., OpenAI TTS):

1. Add the engine identifier to the config schema in `config/tts.json`, e.g.
   `"engine": "openai"` along with any engine-specific keys like `"openai_voice"`.

2. In `Speaker._build_cmd()`, add an `elif engine == "openai":` branch that
   returns the appropriate command list. For streaming to an audio device you
   may need a helper script; keep the return value as a list of strings that
   `subprocess.Popen` can execute.

3. Keep `"say"` as the fallback so the tool degrades gracefully when the new
   engine is unavailable.

4. Document any new dependency (Python package, API key env-var) in this file
   and in `setup.sh` under a clearly labelled optional section.

5. Test the new engine path with `echo '{"cmd":"speak","text":"test"}' | nc -U /tmp/tts_daemon.sock`
   after restarting the daemon with the new config.

Rule: never make the daemon depend on a network service at start-up. Engines
that require network access must fail gracefully and fall back to `say`.

---

## Speech Content Guidelines

### What SHOULD be spoken

- Short, natural-language summaries of tool calls: "Reading config dot json",
  "Running git status", "Searching for pattern in source files".
- The final assistant response at Stop events — truncated to `max_chars`.
- Notification messages from Claude that are short enough to be useful.
- Error summaries when a tool fails (if hook authors choose to add this).

### What SHOULD NOT be spoken

- Raw JSON, code blocks, or stack traces — the `sanitise()` function in the
  daemon strips fenced code blocks, inline code, and URLs before speaking.
- File contents (never pass `tool_input.new_string` or similar to `speak.sh`).
- Duplicate or very similar consecutive phrases — hooks should check for
  redundancy before enqueuing.
- Tools in the `skip_tools` list in `config/tts.json`. The default list
  includes `TodoWrite` because internal bookkeeping creates noise with no
  user value.
- Long responses verbatim — always truncate to `max_chars` with an ellipsis.
  The goal is ambient awareness, not a screen reader.

### Phrase style

- Prefer gerund phrases: "Reading file", not "The agent is reading the file".
- Omit articles where natural: "Searching code" not "Searching the code".
- Include the most informative detail available: file basename, first 40 chars
  of a shell command, or search pattern — never the full path.
- Keep phrases under 10 words to avoid blocking the hook for too long.

---

## Operational Rules

1. Never modify `~/.claude/settings.json` directly without first backing it up.
   Always use `setup.sh` or the Python merge logic embedded in it.

2. The daemon must remain a single Python file with zero third-party imports.
   All stdlib. Complexity belongs in the daemon, not in the shell hooks.

3. Hook scripts must exit 0 in all cases. Never let a speech failure break
   Claude Code's operation. Use `|| true` liberally.

4. Do not store API keys or credentials anywhere in this repository.
   If an engine requires a key, read it from an environment variable at
   runtime and document the variable name here.

5. `setup.sh` must remain idempotent. Running it twice must produce the
   same result as running it once. Test this before committing changes.

6. Keep this file (`rules/agent_rules.md`) up to date whenever you change
   the architecture, add a new engine, or discover a new failure mode.
