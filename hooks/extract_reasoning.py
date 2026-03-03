#!/usr/bin/env python3
import sys
import json
import hashlib
import os
import re
import fcntl


def extract_best(content):
    """
    Extract the best text from a message content field.
    Prefers 'thinking' blocks (internal monologue, richest signal) over
    'text' blocks (polished output, often brief like "Let me read that file").
    Falls back to plain string content.
    """
    if isinstance(content, list):
        thinking = ""
        text = ""
        for b in content:
            if not isinstance(b, dict):
                continue
            btype = b.get("type")
            if btype == "thinking":
                thinking += b.get("thinking", "")
            elif btype == "text":
                text += b.get("text", "")
        return (thinking.strip() or text.strip())
    elif isinstance(content, str):
        return content.strip()
    return ""


def extract_text_only(content):
    """
    Extract only 'text' blocks — used for hash consistency with stop.sh.
    (stop.sh hashes text blocks, so we must hash the same string.)
    """
    if isinstance(content, list):
        t = ""
        for b in content:
            if isinstance(b, dict) and b.get("type") == "text":
                t += b.get("text", "")
        return t.strip()
    elif isinstance(content, str):
        return content.strip()
    return ""


def main():
    if len(sys.argv) < 3:
        sys.exit(0)
    transcript_path, hash_file = sys.argv[1], sys.argv[2]

    try:
        with open(transcript_path, encoding="utf-8", errors="replace") as f:
            lines = f.readlines()
    except OSError:
        sys.exit(0)

    # Scan all assistant entries tracking both text and thinking blocks by index.
    # We want the most recent thinking block for the current turn; if none, fall
    # back to the most recent text block.
    last_thinking      = ""
    last_thinking_idx  = -1
    last_text          = ""
    last_text_idx      = -1

    for idx, line in enumerate(lines):
        line = line.strip()
        if not line:
            continue
        try:
            outer = json.loads(line)
            inner = outer.get("message", outer)
            if inner.get("role") != "assistant":
                continue
            content = inner.get("content", [])
            if isinstance(content, list):
                for b in content:
                    if not isinstance(b, dict):
                        continue
                    btype = b.get("type")
                    if btype == "thinking" and b.get("thinking", "").strip():
                        last_thinking     = b["thinking"].strip()
                        last_thinking_idx = idx
                    elif btype == "text" and b.get("text", "").strip():
                        last_text     = b["text"].strip()
                        last_text_idx = idx
            elif isinstance(content, str) and content.strip():
                last_text     = content.strip()
                last_text_idx = idx
        except Exception:
            continue

    # Prefer thinking if it appeared after the last text block
    spoken_text = last_thinking if last_thinking_idx > last_text_idx else last_text
    # Always hash the text block so stop.sh dedup stays consistent
    hash_text   = last_text or last_thinking

    if len(spoken_text) < 20:
        sys.exit(0)

    h         = hashlib.md5(hash_text.encode()).hexdigest()
    lock_file = hash_file + ".lock"
    try:
        lf = open(lock_file, "w", encoding="utf-8")
        fcntl.flock(lf, fcntl.LOCK_EX)
        try:
            existing = (
                open(hash_file, encoding="utf-8").read().splitlines()
                if os.path.exists(hash_file) else []
            )
            if h in set(existing):
                sys.exit(0)
            existing.append(h)
            if len(existing) > 500:
                existing = existing[-500:]
            with open(hash_file, "w", encoding="utf-8") as hf:
                hf.write("\n".join(existing))
        finally:
            fcntl.flock(lf, fcntl.LOCK_UN)
            lf.close()
    except Exception:
        sys.exit(0)

    # Clean up text for speech
    text = spoken_text
    text = re.sub(r"```[\s\S]*?```", "", text)
    text = re.sub(r"`[^`]*`", "", text)
    text = re.sub(r"https?://\S+", "", text)
    text = re.sub(r"\[([^\]]+)\]\([^\)]+\)", r"\1", text)
    text = re.sub(r"^#{1,6}\s+", "", text, flags=re.MULTILINE)
    text = re.sub(r"[*_~]+", "", text)
    text = re.sub(r"\s+", " ", text).strip()

    if len(text) > 450:
        positions = [text.rfind(e, 0, 450) for e in [". ", "! ", "? "]]
        pos = max((p for p in positions if p > 120), default=-1)
        text = text[:pos + 1] if pos != -1 else text[:450] + "..."

    print(text)


if __name__ == "__main__":
    main()
