#!/usr/bin/env python3
"""Check live forge JSON for review conditions and validate local QA receipts.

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
CHECKBOX = re.compile(r"^\[([ xX])\]\s+")
QUOTE_MARKER = re.compile(r"[ \t]*>[ \t]?")
HEADING = re.compile(r"^#{1,6}(?:\s+|$)")
FENCE = re.compile(r"^(`{3,}(?=[^`]*$)|~{3,})(.*)$")
INLINE_CODE_OR_COMMENT = re.compile(r"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)|<!--")
TABLE_RULE = re.compile(r"^\s*\|?\s*:?-+:?\s*(?:\|\s*:?-+:?\s*)+\|?\s*$")
UNTIL_REVIEW = r"\buntil\b[^,]*\b(?:qa|review|sign[ -]off)\b"
MERGE_TIMING = r"(?:before (?:the )?merg(?:e|ing)|prior to (?:the )?merge)"
REVIEW = re.compile(
    r"\b(?:qa|sign[ -]off|re-review)\b"
    r"|\b(?:independent|human|captain|peer|manual|owner|clean)(?:\s+\w+){0,2}\s+review\b"
    r"|\b[^\W_]+(?:'s|s')\s+review\b"
    r"|\breview(?:\s*:\s*|\s+)(?:(?:is|remains|still)\s+)*(?:pending|required|needed|before|prior to)\b"
    r"|\b(?:awaits?|awaiting|waits? for|waiting for|pending|requires?|needs?)\s+(?:(?:a|the)\s+)?review\b"
    rf"|{UNTIL_REVIEW}",
    re.IGNORECASE,
)
OWED = re.compile(
    r"\b(?:awaits?|awaiting|waits? for|waiting for|pending|requir(?:e|es|ed|ing)"
    rf"|need(?:s|ed)?|{MERGE_TIMING})\b"
    rf"|{UNTIL_REVIEW}",
    re.IGNORECASE,
)
SETTLED = re.compile(
    r"\b(?:(?:not|no longer)\s+(?:required|needed|pending|awaited)"
    r"|no\s+(?:\w+\s+){0,4}(?:review|qa|sign[ -]off)\s+(?:is\s+)?(?:required|needed)"
    rf"|has passed|passed)\b(?:\s+{MERGE_TIMING}\b)?"
    r"|\b(?:is complete|already (?:completed?|approved|signed off)|has signed off)\b"
    r"|\b(?:was|were)\s+(?:still\s+)?(?:pending|required|needed)\b",
    re.IGNORECASE,
)
REVIEW_STATUS = re.compile(r"review\s*:\s*(pending|pass(?:ed)?|complete[d]?|fail(?:ed)?|skip(?:ped)?)[.!?]?",
                           re.IGNORECASE)
PIPELINE_SUMMARY = re.compile(
    r"^review\s+step\s*:\s*clean\s+codex\s+review\s+pending(?:;\s*|[.!?]?$)",
    re.IGNORECASE,
)
FIELD = re.compile(r"^(?P<bold>\*\*|__)?(Reviewer|Head reviewed|Verdict)"
                   r"(?:(?P=bold):|:(?P=bold)|:)(.*)$")
URL = re.compile(r"https://[^\s<>()\[\]`*\"']+")


def printable(text):
    return "".join(char for char in text if unicodedata.category(char) not in {"Cc", "Cf", "Cs"})


def markdown_lines(body):
    """Yield visible lines with comments and fences removed."""
    in_comment = False
    fence = ""
    fence_quote_depth = 0
    fence_list_indent = 0
    list_quote_depth = 0
    list_indents = []
    for raw in body.splitlines():
        quote_ends = [0]
        while quote := QUOTE_MARKER.match(raw, quote_ends[-1]):
            quote_ends.append(quote.end())
        quote_depth = len(quote_ends) - 1
        if fence and quote_depth >= fence_quote_depth:
            content = raw[quote_ends[fence_quote_depth]:].expandtabs(4)
            if not content.strip() or content.startswith(" " * fence_list_indent):
                marker = FENCE.match(content.lstrip())
                if marker and marker[1].startswith(fence) and not marker[2].strip():
                    fence = ""
                continue
        fence = ""

        line = raw[quote_ends[-1]:]
        if quote_depth != list_quote_depth:
            list_quote_depth = quote_depth
            list_indents.clear()
        if not in_comment:
            expanded = line.expandtabs(4)
            if expanded.strip():
                indent = len(expanded) - len(expanded.lstrip(" "))
                while list_indents and indent < list_indents[-1]:
                    list_indents.pop()
            item = LIST_MARKER.match(expanded)
            if item:
                list_indents.append(item.end())
            marker = FENCE.match((expanded[item.end():] if item else expanded).lstrip())
            if marker:
                fence = marker[1]
                fence_quote_depth = quote_depth
                fence_list_indent = list_indents[-1] if list_indents else 0
                yield ""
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
        yield printable("".join(visible).replace("\t", " "))


def prose_blocks(body):
    """Join soft wraps and omit Markdown table headers, delimiters and rows."""
    lines = list(markdown_lines(body))
    paragraph = []
    checkbox = None
    in_table = False
    for index, line in enumerate(lines):
        if "|" in line and index + 1 < len(lines) and TABLE_RULE.fullmatch(lines[index + 1]):
            in_table = True
        if in_table and "|" in line:
            if paragraph:
                yield " ".join(paragraph), False, checkbox
                paragraph = []
                checkbox = None
            continue
        in_table = False

        line = line.strip()
        heading = HEADING.match(line)
        setext = (
            bool(line) and index + 1 < len(lines)
            and re.fullmatch(r"\s*(?:=+|-+)\s*", lines[index + 1])
        )
        item = LIST_MARKER.match(line)
        if heading or item or not line or setext:
            if paragraph:
                yield " ".join(paragraph), False, checkbox
            paragraph = []
            checkbox = None
        if heading:
            yield line[heading.end():].rstrip("# "), True, None
        elif setext:
            yield line, True, None
        elif line:
            if item:
                line = line[item.end():]
                task = CHECKBOX.match(line)
                if task:
                    checkbox = task[1]
                    line = line[task.end():]
            if not PIPELINE_SUMMARY.fullmatch(review_words(line)):
                paragraph.append(line)
    if paragraph:
        yield " ".join(paragraph), False, checkbox


def review_words(text):
    return re.sub(r"[*_`]", "", text).replace("’", "'")


def conditions(body):
    for prose, heading, checkbox in prose_blocks(body):
        if checkbox in {"x", "X"}:
            continue
        for sentence in re.split(r"(?<=[.!?])\s+", prose):
            words = PIPELINE_SUMMARY.sub("", review_words(sentence))
            if heading and re.fullmatch(r"for\s+.+(?:'s|s')\s+review[.!]?", words, re.IGNORECASE):
                yield sentence
                continue
            status = REVIEW_STATUS.fullmatch(words)
            if status and (checkbox != " " or status[1].lower() != "pending"):
                continue
            is_review = REVIEW.search(words)
            if checkbox == " " and (is_review or re.search(r"\breview\b", words, re.IGNORECASE)):
                yield f"[ ] {sentence}"
            elif is_review and OWED.search(SETTLED.sub(" ", words)):
                yield sentence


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
        print("  - could not read the live pull request body for QA conditions")
        return 1
    owed = list(dict.fromkeys(conditions(body)))
    if not owed:
        return 0
    if waiver == "true":
        for condition in owed:
            print(f'notice: --allow-missing-qa waived "{condition}"')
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
    for condition in owed:
        print(f'  - outstanding review condition: "{condition}"')
    print(f'  - QA evidence needed. Searched folder "{printable(folder)}" for {PATTERN},')
    print(f"    URL {pr_url}, full head {live_head}, Reviewer: QA Engineer and Verdict: PASS.")
    for detail in details:
        print(f"    - {detail}")
    print("    Use attended --allow-missing-qa only for the captain's explicit word on this pull request.")
    return 1


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
