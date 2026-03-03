# Claude Code Speech Narrator - Build Plan

## Goal
Turn Claude Code's thought process (tool calls, reasoning, responses) into spoken audio
using macOS TTS (say command) with an optional OpenAI TTS upgrade path.

## Architecture
```
Claude Code → Hooks (PreToolUse / Stop) → TTS Daemon (queue) → macOS say
```

## Components
- [ ] `tts/daemon.py` — Background process, unix socket, sequential speech queue
- [ ] `tts/speak.sh` — Thin CLI wrapper: `speak.sh "text"` → queues to daemon
- [ ] `hooks/pre_tool.sh` — Parses PreToolUse JSON, generates natural speech, calls speak.sh
- [ ] `hooks/stop.sh` — Parses Stop JSON, extracts assistant response, speaks it
- [ ] `config/tts.json` — Voice, speed, engine (say|openai), max_chars settings
- [ ] `setup.sh` — One-shot installer: configures ~/.claude/settings.json hooks
- [ ] `rules/agent_rules.md` — Self-written agent rules for this project

## Task Breakdown
- [ ] 1. TTS Daemon: queue + socket + macOS say integration
- [ ] 2. Hook Scripts: pre_tool + stop with smart NL generation
- [ ] 3. Config + Setup: installer + settings injection
- [ ] 4. Integration: wire everything together, test end-to-end

## Review
<!-- Added after completion -->
