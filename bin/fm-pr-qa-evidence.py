#!/usr/bin/env python3
"""Check live forge JSON for QA or review mentions and validate local QA receipts.

Usage: python3 fm-pr-qa-evidence.py BODY_FIELD CONFIG PR_URL HEAD true|false
Read the forge payload from stdin and print detail for the caller's merge verdict.
"""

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
LIST_BLOCK = re.compile(r"( {0,3}(?:[-+*]|\d{1,9}[.)]))(?: {1,4}(?! )| |$)")
QUOTE_MARKER = re.compile(r" {0,3}> ?")
HEADING = re.compile(r"^#{1,6}(?:\s+|$)")
BLOCK_END = re.compile(r" {0,3}(?:\*(?: *\*){2,}|-(?: *-){2,}|_(?: *_){2,}|=+) *$")
FENCE = re.compile(r" {0,3}(`{3,}(?=[^`]*$)|~{3,})(.*)$")
INLINE_CODE_OR_COMMENT = re.compile(r"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)|<!--")
REVIEW = re.compile(
    r"(?<![^\W_])(?:qa|review(?:s|ed|ing|ers?)?|sign[ _-]?offs?)(?![^\W_])",
    re.IGNORECASE,
)
QA_NOT_REQUIRED = "QA: not required"
FIELD = re.compile(r"^(?P<bold>\*\*|__)?(Reviewer|Head reviewed|Verdict)"
                   r"(?:(?P=bold):|:(?P=bold)|:)(.*)$")
URL = re.compile(r"https://[^\s<>()\[\]`*\"']+")


def printable(text):
    return "".join(char for char in text if unicodedata.category(char) not in {"Cc", "Cf", "Cs"})


def markdown_lines(body):
    """Yield source lines and their visible text outside code blocks."""
    in_comment = False
    in_paragraph = False
    fence = ""
    containers = []
    for raw in re.split(r"\r\n?|\n", body):
        line = raw.expandtabs(4)
        depth = 0
        for indent in containers:
            if indent is None:
                quote = QUOTE_MARKER.match(line)
                if not quote:
                    break
                line = line[quote.end():]
            else:
                if line.strip() and not line.startswith(" " * indent):
                    break
                line = line[indent:]
            depth += 1
        if depth < len(containers):
            del containers[depth:]
            fence = ""
            in_paragraph = False

        if fence:
            marker = FENCE.match(line)
            if marker and marker[1].startswith(fence) and not marker[2].strip():
                fence = ""
            continue

        if not in_comment:
            while not BLOCK_END.fullmatch(line):
                quote = QUOTE_MARKER.match(line)
                item = LIST_BLOCK.match(line)
                if quote:
                    containers.append(None)
                    line = line[quote.end():]
                elif item:
                    line = line[item.end():]
                    containers.append(item.end() if line.strip() else item.end(1) + 1)
                else:
                    break
                in_paragraph = False

            if not in_paragraph and line.startswith("    "):
                continue
            marker = FENCE.match(line)
            if marker:
                fence = marker[1]
                in_paragraph = False
                continue

        visible = []
        while line:
            if in_comment:
                _, closing, line = line.partition("-->")
                in_comment = not closing
                continue
            for token in INLINE_CODE_OR_COMMENT.finditer(line):
                if token[0] == "<!--":
                    visible.append(line[:token.start()])
                    line = line[token.end():]
                    in_comment = True
                    break
            else:
                visible.append(line)
                break

        line = printable("".join(visible)).strip()
        heading = HEADING.match(line)
        in_paragraph = bool(line) and not heading and not BLOCK_END.fullmatch(line)
        yield raw, line[heading.end():].rstrip("# ") if heading else line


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
    mentions = {}
    for raw, line in markdown_lines(body):
        if raw == line == QA_NOT_REQUIRED:
            return 0
        if REVIEW.search(line):
            mentions[line] = None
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
