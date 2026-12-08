#!/usr/bin/env python3
"""Read-only reader for what Claude Code records about a home's helm session.

Owns how the helm session is found and what its records mean.
bin/fm-watcher-liveness.sh and bin/fm-stop-log.py are its two readers.

Usage:
  fm_helm_transcript.py open-card --home <dir>

Prints `<episode> TAB <opened-epoch>` for the verified helm's oldest confirmed
open AskUserQuestion, or nothing when its transcript shows no open card.
Exit 1 means the live session could not be verified or read.

Two records are read, both under $CLAUDE_CONFIG_DIR (default ~/.claude):

  sessions/<pid>.json   the live session id for the home's verified lock owner.
  projects/.../*.jsonl  the session transcript: Stops, compacts, and
                        AskUserQuestion cards with their headers.

A card whose turn has ended or moved on without a result was abandoned.
"""

import sys

sys.dont_write_bytecode = True

import argparse
import datetime
import glob
import hashlib
import json
import os
import re
import subprocess

MARKERS = (b"stop_hook_summary", b"compact_boundary", b"AskUserQuestion")
SESSION_ID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.I)
SECRET = re.compile(
    r"\b(?:pass(?:word|phrase|wd)s?|secrets?|credentials?|bearer|"
    r"(?:api|access|private|ssh|client|signing)[ _-]*keys?|"
    r"(?:access|auth|refresh|session|api)[ _-]*tokens?)\b|"
    r"\b(?:keys?|tokens?)\s*[:=]|"
    r"\b(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AKIA|ASIA)[\w-]{8,}|"
    r"\beyJ[\w-]+\.[\w-]+\.[\w-]+|"
    r"://[^/\s]+:[^/\s]+@|\b[A-Za-z0-9_+/=-]{24,}\b",
    re.I,
)
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


class Card:
    def __init__(self, card_id, message_id, header, opened):
        self.id = card_id
        self.message_id = message_id
        self.header = header
        self.opened = opened
        self.closed = None
        self.outcome = "open"

    def close(self, when, outcome):
        self.closed = when
        self.outcome = outcome


class Session:
    def __init__(self, path):
        self.id = os.path.splitext(os.path.basename(path))[0]
        self.first = None
        self.last = None
        self.stops = []
        self.compacts = []
        self.cards = []

    def open_cards(self):
        return [card for card in self.cards if card.outcome == "open"]


def epoch(stamp):
    try:
        return datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def _load(raw):
    try:
        record = json.loads(raw)
    except ValueError:
        return None
    return record if isinstance(record, dict) else None


def _headers(tool_input):
    questions = tool_input.get("questions") if isinstance(tool_input, dict) else None
    names = []
    for question in questions if isinstance(questions, list) else []:
        header = question.get("header") if isinstance(question, dict) else None
        if isinstance(header, str) and header.strip():
            names.append(re.sub(r"[\s\x00-\x1f\x7f]+", " ", header).strip())
    return " / ".join("[redacted]" if SECRET.search(name) else name
                      for name in names)[:80] or "(no header)"


def _message(record):
    message = record.get("message")
    return message if isinstance(message, dict) else {}


def _blocks(record):
    content = _message(record).get("content")
    return [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []


def _apply(session, record, when):
    kind, subtype = record.get("type"), record.get("subtype")
    if kind == "system" and subtype in ("stop_hook_summary", "turn_duration"):
        if subtype == "stop_hook_summary":
            session.stops.append(when)
        for card in session.open_cards():
            card.close(when, "abandoned")
    elif kind == "system" and subtype == "compact_boundary":
        meta = record.get("compactMetadata")
        meta = meta if isinstance(meta, dict) else {}
        session.compacts.append((when, meta.get("preTokens"), meta.get("postTokens")))
    elif kind == "assistant":
        message_id = _message(record).get("id")
        for card in session.open_cards():
            if card.message_id != message_id:
                card.close(when, "abandoned")
        for block in _blocks(record):
            card_id = block.get("id")
            if (block.get("type") == "tool_use" and block.get("name") == "AskUserQuestion"
                    and isinstance(card_id, str) and card_id):
                session.cards.append(Card(card_id, message_id, _headers(block.get("input")), when))
    elif kind == "user":
        for block in _blocks(record):
            if block.get("type") != "tool_result":
                continue
            for card in session.open_cards():
                if card.id == block.get("tool_use_id"):
                    card.close(when, "dismissed" if block.get("is_error") else "answered")


def scan(path):
    """Read one transcript. Only lines that can matter are parsed."""
    session = Session(path)
    last_stamped = None
    with open(path, "rb") as handle:
        for raw in handle:
            if b'"timestamp"' not in raw:
                continue
            last_stamped = raw
            relevant = session.first is None or session.open_cards()
            if not relevant and not any(marker in raw for marker in MARKERS):
                continue
            record = _load(raw)
            when = epoch(record.get("timestamp")) if record else None
            if when is None or record.get("isSidechain"):
                continue
            if session.first is None:
                session.first = when
            session.last = when
            _apply(session, record, when)
    last = _load(last_stamped) if last_stamped else None
    if last and not last.get("isSidechain"):
        session.last = epoch(last.get("timestamp")) or session.last
    return session


def claude_dir():
    return os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")


def home_transcripts(home):
    """Every transcript Claude keeps for sessions started in this home."""
    slug = re.sub(r"[^A-Za-z0-9]", "-", os.path.realpath(home))
    paths = glob.glob(os.path.join(glob.escape(claude_dir()), "projects", slug, "*.jsonl"))
    return [path for path in paths
            if SESSION_ID.fullmatch(os.path.splitext(os.path.basename(path))[0])]


def live_session_id(home):
    """The Claude session id for one verified snapshot of the home lock."""
    owner = subprocess.run(
        ["bash", "-c", '''
          export FM_HOME="$1"
          . "$2/fm-session-lock-record-lib.sh"
          fm_session_lock_read "$FM_HOME/state/.lock" &&
            [ -n "$FM_SESSION_LOCK_START" ] &&
            [ "$FM_SESSION_LOCK_KIND" != startup ] &&
            fm_session_owner_liveness "$FM_SESSION_LOCK_PID" "$FM_SESSION_LOCK_START" &&
            printf '%s\n' "$FM_SESSION_LOCK_PID"
        ''', "_", home, SCRIPT_DIR],
        capture_output=True, text=True,
    )
    if owner.returncode:
        return None
    try:
        pid = int(owner.stdout)
        path = os.path.join(claude_dir(), "sessions", "%d.json" % pid)
        with open(path, encoding="utf-8") as handle:
            record = json.load(handle)
        sid = record["sessionId"]
        if (record["pid"] == pid and os.path.realpath(record["cwd"]) == os.path.realpath(home)
                and SESSION_ID.fullmatch(sid)):
            return sid
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def main(argv):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("command", choices=["open-card"])
    parser.add_argument("--home", required=True)
    args = parser.parse_args(argv)
    sid = live_session_id(args.home)
    if sid is None:
        print("no verified live Claude session holds this home's lock", file=sys.stderr)
        return 1
    path = next((p for p in home_transcripts(args.home) if os.path.basename(p) == sid + ".jsonl"), None)
    if path is None:
        return 0
    try:
        cards = scan(path).open_cards()
    except OSError:
        print("could not read the live Claude transcript", file=sys.stderr)
        return 1
    if cards:
        card = min(cards, key=lambda item: item.opened)
        episode = hashlib.sha256((sid + "\0" + card.id).encode("utf-8")).hexdigest()
        print("%s\t%d" % (episode, card.opened))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
