#!/usr/bin/env python3
"""Check live forge JSON for QA or review mentions and validate local QA receipts.

Usage: python3 fm-pr-qa-evidence.py BODY_FIELD CONFIG PR_URL HEAD true|false
Read the forge payload from stdin and print detail for the caller's merge verdict.
"""

from bisect import bisect_right
import fnmatch
import json
import os
from pathlib import Path
import re
import stat
import sys
import unicodedata


PATTERN = "qa-*.md"
LIST_MARKER = re.compile(r"^\s*(?:[-+*]|\d+[.)])\s+")
WORD_SEPARATOR = r"(?:\s*[-_]\s*|\s+)"
REVIEW = re.compile(
    rf"(?<![^\W_])(?:qa|quality{WORD_SEPARATOR}assurance|review(?:s|ed|ing|ers?)?"
    rf"|sign(?:offs?|(?:ed|ing|s)?{WORD_SEPARATOR}offs?))(?![^\W_])",
    re.IGNORECASE,
)
QA_NOT_REQUIRED = "QA: not required"
FIELD = re.compile(r"^(?P<bold>\*\*|__)?(Reviewer|Head reviewed|Verdict)"
                   r"(?:(?P=bold):|:(?P=bold)|:)(.*)$")
URL = re.compile(r"https://[^\s<>()\[\]`*\"']+")


def printable(text):
    return "".join(char for char in text if unicodedata.category(char) not in {"Cc", "Cf", "Cs"})


def review_mentions(lines):
    text = "\n".join(printable(" ".join(line.split())) for line in lines)
    text = "".join("-" if unicodedata.category(char) == "Pd" else char for char in text)
    excerpts = set()
    for view in (text, re.sub(r"[*_~`]", "", text)):
        line_starts = [0, *(newline.end() for newline in re.finditer("\n", view))]
        for match in REVIEW.finditer(view):
            start = bisect_right(line_starts, match.start()) - 1
            end = bisect_right(line_starts, match.end() - 1)
            excerpts.add((start, end))
    for start, end in sorted(excerpts):
        yield printable(" ".join(lines[start:end]).replace("\t", " "))


def evidence_folder(config):
    try:
        # Configuration is local. Refuse special files so the lookup cannot
        # block on a pipe in place of the one-line config.
        if not config.is_file():
            return "(unconfigured)", "config/qa-evidence-dir is absent or unreadable"
        folder = config.read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return "(unconfigured)", "config/qa-evidence-dir is unreadable"
    if folder.endswith("\n"):
        folder = folder[:-1]
    if not folder.startswith("/") or printable(folder) != folder:
        return "(unconfigured)", "config/qa-evidence-dir must contain one absolute path"
    return folder, ""


def receipt_text(folder_fd, name):
    # Pin lookup to the opened directory. Reject symlinks at open time and
    # check the opened file again before reading it, even after replacement.
    info = os.stat(name, dir_fd=folder_fd, follow_symlinks=False)
    if not stat.S_ISREG(info.st_mode):
        return ""
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder_fd)
    with os.fdopen(fd, encoding="utf-8", newline="") as receipt:
        return receipt.read() if stat.S_ISREG(os.fstat(receipt.fileno()).st_mode) else ""


def receipt_result(receipt, pr_url, live_head):
    def url_value(match):
        value = match[0].rstrip(".,;")
        if match.start() >= 2 and receipt[match.start() - 2:match.start()] == "__" and value.endswith("__"):
            return value[:-2]
        return value

    if not any(url_value(match) == pr_url for match in URL.finditer(receipt)):
        return "", False, False

    fields = {}
    for line in receipt.split("\n"):
        line = unwrap(LIST_MARKER.sub("", line.rstrip("\r"), count=1).strip(" \t"))
        match = FIELD.fullmatch(line)
        if match:
            fields.setdefault(match[2], []).append(unwrap(match[3].strip(" \t")))
    missing = [name for name in ("Reviewer", "Head reviewed", "Verdict") if not any(fields.get(name, []))]
    reviewers = fields.get("Reviewer", [])
    heads = fields.get("Head reviewed", [])
    if "QA Engineer" in reviewers and live_head in heads:
        if reviewers != ["QA Engineer"] or heads != [live_head]:
            return "ambiguous Reviewer or Head reviewed field", False, True
        if fields.get("Verdict") == ["PASS"]:
            return "", True, False
        verdicts = printable(", ".join(fields.get("Verdict", [])))
        return (
            f"qualified or non-pass verdict {verdicts!r}" if any(fields.get("Verdict", []))
            else "missing field Verdict",
            False,
            True,
        )
    if missing:
        return f"missing field {', '.join(missing)}", False, False
    if fields["Reviewer"] != ["QA Engineer"]:
        return "Reviewer must be QA Engineer", False, False
    return f"other or ambiguous head {printable(', '.join(heads))!r}", False, False


def unwrap(value):
    for marker in ("**", "__", "`"):
        if value.startswith(marker) and value.find(marker, len(marker)) == len(value) - len(marker):
            return value[len(marker):-len(marker)].strip(" \t")
    return value


def check_receipts(folder_fd, pr_url, live_head):
    passed = False
    blocked = False
    details = []
    for name in sorted(os.listdir(folder_fd)):
        if not fnmatch.fnmatchcase(name, PATTERN):
            continue
        try:
            text = receipt_text(folder_fd, name)
        except (OSError, UnicodeError):
            details.append(f"{printable(name)}: could not read candidate receipt")
            continue
        reason, is_pass, is_blocked = receipt_result(text, pr_url, live_head)
        if reason:
            details.append(f"{printable(name)}: {printable(reason)}")
        passed |= is_pass
        blocked |= is_blocked
    return passed and not blocked, details


def main(body_field, config, pr_url, live_head, waiver):
    try:
        body = json.load(sys.stdin)[body_field]
    except (ValueError, UnicodeError, KeyError, TypeError):
        body = None
    else:
        if body_field == "description" and body is None:
            body = ""
    if not isinstance(body, str):
        print("  - could not read the live pull request body for QA or review mentions")
        return 1
    lines = re.split(r"\r\n?|\n", body)
    if lines[0] == QA_NOT_REQUIRED:
        return 0
    mentions = dict.fromkeys(review_mentions(lines))
    if not mentions:
        return 0
    if waiver == "true":
        for mention in mentions:
            print(f'notice: --allow-missing-qa waived "{mention}"')
        return 0

    folder, config_error = evidence_folder(Path(config))
    passed, details = False, []
    if config_error:
        details = [config_error]
    else:
        try:
            # Open the configured directory once and use only its descriptor.
            directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
            try:
                passed, details = check_receipts(directory, pr_url, live_head)
            finally:
                os.close(directory)
        except OSError:
            details = ["configured QA evidence folder is missing or unreadable"]
    if passed:
        return 0
    for mention in mentions:
        print(f'  - QA or review mention: "{mention}"')
    print(f'  - QA evidence needed. Searched folder "{printable(folder)}" for {PATTERN},')
    print(f"    URL {pr_url}, full head {live_head}, Reviewer: QA Engineer and Verdict: PASS.")
    for detail in details:
        print(f"    - {detail}")
    print("    Use attended --allow-missing-qa only for the captain's explicit word on this pull request.")
    return 1


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
