#!/usr/bin/env python3
"""Read-only reader for what Claude Code records about a home's helm session.

Owns how the helm session is found and what its records mean.
bin/fm-watcher-liveness.sh and bin/fm-stop-log.py are its two readers.

Usage:
  fm_helm_transcript.py open-card --home <dir>

Prints `<episode> TAB <opened-epoch> TAB <header>` when the home's helm is
waiting on a human, or nothing when it is not. The header is empty when Claude
has not recorded it yet. Exit 1 means the question could not be answered.

Two records are read, both under $CLAUDE_CONFIG_DIR (default ~/.claude):

  sessions/<pid>.json   the live session's status. The pid is the one in
                        <home>/state/.lock. Status "waiting" means the helm is
                        blocked on a human, since its statusUpdatedAt.
  projects/.../*.jsonl  the session transcript: Stops, compacts, and
                        AskUserQuestion cards with their headers.

The status is the only live signal. Claude Code holds a card back from the
transcript until it is answered, so the transcript alone would report no card
for as long as one is open. A card the transcript does show as open still
counts. One whose turn has ended or moved on without a result was abandoned.
"""

import sys

sys.dont_write_bytecode = True

import argparse
import datetime
import glob
import json
import os
import re

MARKERS = (b"stop_hook_summary", b"compact_boundary", b"AskUserQuestion")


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
    return " / ".join(names)[:80] or "(no header)"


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
            if block.get("type") == "tool_use" and block.get("name") == "AskUserQuestion":
                session.cards.append(
                    Card(str(block.get("id")), message_id, _headers(block.get("input")), when)
                )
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
            _apply(session, record, when)
    last = _load(last_stamped) if last_stamped else None
    session.last = (epoch(last.get("timestamp")) if last else None) or session.first
    return session


def claude_dir():
    return os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude")


def home_transcripts(home):
    """Every transcript Claude keeps for sessions started in this home."""
    slug = re.sub(r"[^A-Za-z0-9]", "-", os.path.realpath(home))
    return glob.glob(os.path.join(glob.escape(claude_dir()), "projects", slug, "*.jsonl"))


def live_session(home):
    """The session record of the live process holding this home's lock, or None."""
    try:
        with open(os.path.join(home, "state", ".lock"), encoding="utf-8") as handle:
            pid = int(handle.readline().strip())
        os.kill(pid, 0)
        with open(os.path.join(claude_dir(), "sessions", "%d.json" % pid), encoding="utf-8") as handle:
            record = json.load(handle)
        if os.path.realpath(record["cwd"]) != os.path.realpath(home):
            return None
        if not isinstance(record["sessionId"], str) or not isinstance(record["status"], str):
            return None
        record["since"] = record["statusUpdatedAt"] / 1000
        return record
    except (OSError, OverflowError, ValueError, KeyError, TypeError):
        return None


def waiting(record):
    return record is not None and record["status"] == "waiting"


def helm_transcript(home):
    """The live helm's transcript, else this home's newest, else None."""
    record = live_session(home)
    paths = home_transcripts(home)
    for path in paths:
        if record and os.path.basename(path) == record["sessionId"] + ".jsonl":
            return path
    return max(paths, key=os.path.getmtime, default=None)


def main(argv):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("command", choices=["open-card"])
    parser.add_argument("--home", required=True)
    args = parser.parse_args(argv)
    record = live_session(args.home)
    path = helm_transcript(args.home)
    try:
        cards = scan(path).open_cards() if path else []
    except OSError:
        cards = []
    if waiting(record):
        header = cards[0].header if cards else ""
        print("%s-%d\t%d\t%s" % (record["sessionId"], record["since"], record["since"], header))
    elif cards:
        print("%s\t%d\t%s" % (cards[0].id, cards[0].opened, cards[0].header))
    elif record is None:
        print("no live Claude session with a status holds this home's lock", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
