# Claude Code Sentinel

**Ambient awareness for Claude Code.** Step away while Claude works — hear a heartbeat every 2 minutes, get a desktop + phone notification when it finishes.

```
Claude: Done ✓  (6 min)
auth.py, user_model.py  ·  47 tests ✓  ·  6 min
```

macOS only · works with any Claude Code task · no cloud account needed

---

## The problem it solves

Claude Code often runs for 5–30 minutes on complex tasks. While it works, you might be on a call, making coffee, or doing something else. There's no built-in way to know when it's done or if something went wrong.

**Sentinel** sits in the background and tells you:

| Signal | When | How |
|--------|------|-----|
| Still working, 3 minutes in | Every 2 min of silence | Audio (audible from another room) |
| Warning: destructive command | Before `rm -rf`, force push, etc. | Audio + earcon |
| Done ✓ auth.py edited · tests passing | Task complete | Chime + spoken summary + desktop + **phone push** |
| Error: permission denied | Command fails | Audio + earcon |

---

## Quick start

```bash
git clone https://github.com/YOUR_USERNAME/claude-code-sentinel
cd claude-code-sentinel
./setup.sh
```

The installer:
1. Picks a TTS engine (Kokoro local AI voice recommended, or macOS built-in `say`)
2. Installs it and downloads the model if needed
3. Wires hooks into `~/.claude/settings.json`
4. Starts the background daemon
5. **Auto-configures a phone push topic** and shows you how to subscribe

### Phone notifications (optional, takes 2 minutes)

After running `./setup.sh`, you'll see something like:

```
  Phone notifications auto-configured!
  Topic: claude-a3f7b92e

  Subscribe:
    App:  ntfy.sh → + → topic: claude-a3f7b92e
    Web:  https://ntfy.sh/claude-a3f7b92e
```

1. Install the free [ntfy app](https://ntfy.sh/) on your phone (iOS or Android)
2. Tap **+** and enter your topic name
3. Done — your phone will buzz when Claude finishes

No account. No API key. Free forever.

---

## Modes

Set `"mode"` in `config/tts.json`:

### `sentinel` (default) — quiet, signal only

Nearly silent while Claude works. Speaks only for:
- Heartbeat every 2 minutes: *"Still working, 3 minutes in"*
- Destructive command warnings: *"Warning: destructive command"*
- Task complete: Glass chime + *"Fixed JWT validation — all tests passing"*
- Critical errors: *"Error: permission denied"*

Plus desktop + phone notification on every completion.

### `verbose` — narrates everything

Speaks Claude's reasoning before each tool call, announces tool results, narrates test outcomes. For when you want to follow along without watching the screen.

### `silent` — notifications only

No audio at all. Desktop + phone notification on completion only.

**Switch modes** by editing `config/tts.json` and restarting:
```bash
# Change "mode": "sentinel" to "mode": "verbose"
tts/control.sh stop && tts/control.sh start
```

---

## What the completion notification looks like

When Claude finishes, you get two things simultaneously:

**Spoken** (natural language, via TTS):
> *"Fixed JWT validation in auth.py — updated the expiry check and added a test. All 47 tests passing."*

**Desktop + phone notification** (factual digest):
```
Claude: Done ✓  (6 min)
auth.py, user_model.py  ·  47 tests ✓  ·  6 min
```

The notification body is built from what actually happened — files edited, test results, duration — not an LLM guess.

---

## TTS engines

| Engine | Quality | Setup |
|--------|---------|-------|
| **kokoro** (recommended) | ★★★★★ local AI | One-time download ~88 MB |
| **say** | ★★☆☆☆ | Nothing — macOS built-in |
| **openai** | ★★★★☆ | `OPENAI_API_KEY` env var |
| **elevenlabs** | ★★★★★ | `ELEVENLABS_API_KEY` env var |

```bash
./setup.sh --engine kokoro -q   # best quality, ~88 MB download
./setup.sh --engine say         # zero setup, built-in voice
```

### Kokoro voices

```
af_heart  af_bella  af_aoede  af_nova   (female, American)
am_adam   am_michael am_echo            (male, American)
bf_emma   bf_alice  bf_isabella         (female, British)
bm_george bm_lewis  bm_daniel           (male, British)
```

Set in `config/tts.json`:
```json
{ "kokoro_voice": "am_adam" }
```

---

## Configuration

Copy the example and edit:
```bash
cp config/tts.json.example config/tts.json
```

Key settings:

| Key | Default | Description |
|-----|---------|-------------|
| `mode` | `sentinel` | `sentinel` / `verbose` / `silent` |
| `engine` | `say` | TTS engine |
| `heartbeat` | `true` | Speak "still working" in sentinel mode |
| `heartbeat_interval` | `120` | Seconds between heartbeats |
| `notify_desktop` | `true` | macOS notification on completion |
| `ntfy_topic` | auto | Phone push topic (auto-generated on first start) |
| `kokoro_voice` | `af_heart` | Voice for Kokoro engine |
| `kokoro_speed` | `1.1` | Speech rate |
| `max_chars` | `700` | Max characters per utterance |
| `smart_narrate` | `true` | Rewrite reasoning via Claude Haiku (needs `ANTHROPIC_API_KEY`) |

---

## Daemon control

```bash
tts/control.sh start         # start daemon
tts/control.sh stop          # stop daemon
tts/control.sh status        # show mode, ntfy topic, socket health
tts/control.sh clear         # drain speech queue immediately
tts/control.sh test-notify   # send a test notification to verify desktop + phone
```

Logs: `/tmp/tts_daemon.log`

---

## How it works

```
You submit a prompt
        │
  user_prompt.sh ── records turn start time, clears session log, resets queue

Claude works (PreToolUse, PostToolUse fire for each tool)
        │
  post_tool.sh ─── logs to /tmp/tts_session_events:
                     {"t":"write","f":"auth.py"}
                     {"t":"test","pass":47,"fail":0}

  pre_tool.sh ──── sentinel: warns on destructive commands only
                   verbose:  narrates reasoning + tool calls

Claude finishes (Stop hook fires)
        │
  stop.sh ─┬─ reads session events → builds factual digest
            ├─ calls Claude Haiku → spoken summary
            ├─ plays Glass chime
            ├─ speaks summary (urgency=completion, bypasses mode filter)
            └─ sends {"cmd":"notify"} to daemon
                        │
                  daemon.py ─┬─ osascript → macOS notification
                              └─ HTTP POST → ntfy.sh → your phone
```

### Urgency tiers

| Tier | Rate limit | Passes sentinel mode? |
|------|-----------|----------------------|
| `completion` | unlimited | yes |
| `error` | unlimited | yes |
| `normal` | 12/min | verbose only |
| `low` | 4/min | verbose only |

---

## Uninstall

```bash
./uninstall.sh
```

Removes hooks from `~/.claude/settings.json`, stops the daemon. Does not delete model files.

---

## Requirements

- macOS (uses `afplay`, `osascript`, system sounds)
- Python 3.10+
- Claude Code with hooks support
- `jq` (for hooks): `brew install jq`
- `nc` (netcat, for hooks): usually pre-installed

---

## Troubleshooting

**No sound at all**
```bash
tts/control.sh status          # is the daemon running?
tts/control.sh start           # if not, start it
tail -50 /tmp/tts_daemon.log   # check for errors
```

**Phone notifications not arriving**
```bash
tts/control.sh test-notify     # sends a test push
tts/control.sh status          # shows your ntfy topic
# Make sure you're subscribed in the ntfy app to that exact topic
```

**Kokoro not loading**
```bash
# Check which Python the daemon uses
tts/control.sh start           # look for the Python path in output
python3 -c "import kokoro_onnx; print('ok')"
# If that fails, reinstall: pip install kokoro-onnx
```

**Switch from sentinel to verbose**
```bash
# Edit config/tts.json: change "mode": "sentinel" to "mode": "verbose"
tts/control.sh stop && tts/control.sh start
```
