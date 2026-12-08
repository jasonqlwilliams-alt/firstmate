#!/usr/bin/env python3
"""Write daily Firstmate stop logs.

Usage:
  fm-stop-log.py --home <dir> --out-dir <dir>
                 [--date YYYY-MM-DD | --catch-up-from YYYY-MM-DD] [--since <ISO time>]

Writes <out-dir>/firstmate-stop-log-YYYYMMDD.md for one Pacific day (default:
yesterday) and prints its path. --catch-up-from fills missing or partial
entries from the given date through yesterday. The home and its transcripts
are only read.

Sources: the helm's Claude records (bin/fm_helm_transcript.py) and the
watcher cycle log <home>/state/.watch-cycle-exits.log. A value neither source
holds is reported as missing, never estimated.

The entry lives between marker comments. Running the same day again replaces
that entry, and anything else already in the file is kept as it is.

"New compacts since the last entry" counts from where the newest earlier entry
in <out-dir> stopped. --since sets that point by hand, for a first entry or a
backfill; with neither, counting starts at the day's midnight.

FM_STOP_LOG_NOW sets the current time in epoch seconds, for tests.
"""

import sys

sys.dont_write_bytecode = True

import argparse
import datetime
import hashlib
import html
import os
import re
import subprocess
import tempfile
import time
import zoneinfo

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fm_helm_transcript as helm

PACIFIC = zoneinfo.ZoneInfo("America/Los_Angeles")
GAP_SECONDS = 300
BEGIN = "<!-- fm-stop-log:begin -->"
END = "<!-- fm-stop-log:end -->"
THROUGH = re.compile(r"<!-- fm-stop-log:through=(\d+) -->")
LOG_NAME = re.compile(r"firstmate-stop-log-(\d{8})\.md")
CARD_HEADING = "### Open human cards"


def pacific(when):
    return datetime.datetime.fromtimestamp(when, PACIFIC).strftime("%Y-%m-%d %I:%M:%S %p PT")


def duration(seconds):
    minutes, secs = divmod(int(seconds), 60)
    hours, minutes = divmod(minutes, 60)
    if hours:
        return "%dh %02dm %02ds" % (hours, minutes, secs)
    return "%dm %02ds" % (minutes, secs)


def cell(text):
    return str(text).replace("|", "\\|")


def table(columns, rows):
    lines = [columns, ["---"] * len(columns)] + rows
    return "\n".join("| %s |" % " | ".join(cell(c) for c in line) for line in lines)


def tokens(value):
    return "{:,}".format(value) if isinstance(value, int) else "not recorded"


def midnight(day):
    return datetime.datetime.combine(day, datetime.time(), PACIFIC).timestamp()


def log_path(out_dir, day):
    return os.path.join(out_dir, "firstmate-stop-log-%s.md" % day.strftime("%Y%m%d"))


def read_text(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except FileNotFoundError:
        return ""


def last_entry(out_dir, day):
    """Where the newest entry before this day stopped, or None."""
    own = os.path.basename(log_path(out_dir, day))
    for name in sorted(os.listdir(out_dir), reverse=True):
        if LOG_NAME.fullmatch(name) and name < own:
            found = THROUGH.search(read_text(os.path.join(out_dir, name)))
            if found:
                return int(found.group(1))
    return None


def sessions_for(sessions, live, start, end):
    """Every helm session with activity between start and end, oldest first."""
    return [session for session in sessions if session.first < end
            and (session.id == live or session.last >= start)]


def longest_without_stop(session, start, end, now, current):
    """The longest stretch between Stops that touches the day, in full."""
    edges = [(session.first, "session start")] + [(when, "Stop") for when in session.stops]
    edges.append((now, "still open when this was written") if current
                 else (session.last, "last transcript record"))
    best = None
    for (begin, begin_label), (finish, finish_label) in zip(edges, edges[1:]):
        if begin < end and finish > start and (best is None or finish - begin > best[1] - best[0]):
            best = (begin, finish, begin_label, finish_label)
    if best is None:
        return "none in this day"
    return "%s, from %s (%s) to %s (%s)" % (
        duration(best[1] - best[0]), pacific(best[0]), best[2], pacific(best[1]), best[3])


def watcher_cycles(home):
    cycles = []
    for line in read_text(os.path.join(home, "state", ".watch-cycle-exits.log")).splitlines():
        fields = dict(part.split("=", 1) for part in line.split("\t") if "=" in part)
        try:
            pid = int(fields["watcher_pid"])
            start, end = int(fields["started_at"]), int(fields["ended_at"])
            holder, _, identity = fields["lock_before"].partition("|identity:")
            origin, reason = fields["origin"], fields["reason"]
            if (pid > 1 and holder == "pid:%d" % pid and identity not in ("", "none")
                    and 0 < start <= end and origin in ("started", "attached")
                    and reason not in ("confirmation-timeout", "handling-handoff-failed")
                    and (origin == "started" or reason != "arm-interrupted")):
                cycles.append((start, end))
        except (KeyError, ValueError):
            continue
    return sorted(cycles)


def live_cycle_start(home):
    """When the running watcher took its lock, or None if none is beating."""
    result = subprocess.run(
        ["bash", "-c", '''
          unset FM_ROOT FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE STATE
          export FM_HOME="$1"
          FM_WAKE_NO_MKDIR=1 . "$2/fm-wake-lib.sh"
          watch="$FM_HOME/bin/fm-watch.sh"
          [ -e "$watch" ] || watch="$2/fm-watch.sh"
          fm_watcher_healthy "$STATE" "$watch" "$3" "$FM_HOME" &&
            fm_path_mtime "$STATE/.watch.lock"
        ''', "_", home, helm.SCRIPT_DIR, str(GAP_SECONDS)],
        capture_output=True, text=True,
    )
    return int(result.stdout) if result.returncode == 0 else None


def watcher_gaps(home, start, end, now):
    """Gap rows for the day, plus notes on what the cycle log cannot show."""
    cycles = watcher_cycles(home)
    if not cycles:
        return [], ["The watcher cycle log holds no usable rows, so gaps cannot be derived."]
    notes = []
    if cycles[0][0] > start:
        notes.append("The watcher cycle log starts at %s, so earlier gaps cannot be derived."
                     % pacific(cycles[0][0]))
    gaps = []
    covered = cycles[0][1]
    for begin, finish in cycles[1:]:
        if begin - covered > GAP_SECONDS:
            gaps.append((covered, begin))
        covered = max(covered, finish)
    if covered < end:
        # A running cycle is logged only when it ends.
        live = live_cycle_start(home)
        finish = live if live is not None else now
        if finish - covered > GAP_SECONDS:
            gaps.append((covered, live))
    rows = []
    for begin, finish in gaps:
        if begin < end and (finish is None or finish > start):
            rows.append([
                pacific(begin),
                pacific(finish) if finish is not None else "recovery unverified as of %s" % pacific(now),
                duration((now if finish is None else finish) - begin),
            ])
    return rows, notes


def answered(card, current):
    if card.outcome == "open":
        return "still open" if current else "answer not recorded"
    prefix = {"dismissed": "dismissed without an answer, ",
              "abandoned": "never answered, its turn ended "}.get(card.outcome, "")
    return prefix + pacific(card.closed)


def card_section(session, start, end, current):
    cards = [card for card in session.cards
             if card.opened < end and (card.closed is None or card.closed >= start)]
    rows = [[html.escape(card.header, quote=False), pacific(card.opened), answered(card, current)]
            for card in cards]
    return [CARD_HEADING, table(["Header", "Opened PT", "Answered PT"], rows) if rows else "None."]


def session_section(session, since, since_label, start, end, now, current):
    total = sum(1 for compact in session.compacts if compact[0] < end)
    new = [compact for compact in session.compacts if since <= compact[0] < end]
    parts = [table(["Field", "Value"], [
        ["Helm session id", "`%s`" % session.id],
        ["Total compact count", total],
        ["New compacts since the last entry", "%d (%s)" % (len(new), since_label)],
        ["Longest stretch with no Stop",
         longest_without_stop(session, start, end, now, current)],
    ])]
    parts.append("### New compacts")
    parts.append(table(["Time PT", "Tokens before", "Tokens after"], [
        [pacific(when), tokens(before), tokens(after)] for when, before, after in new
    ]) if new else "None.")
    parts.extend(card_section(session, start, end, current))
    return parts


def entry(args, day, now, live, observed, owner_prefix, prior_owners):
    start = midnight(day)
    end = min(midnight(day + datetime.timedelta(days=1)), now)
    previous = last_entry(args.out_dir, day)
    if args.since is not None:
        since, label = args.since, "counted from %s" % pacific(args.since)
    elif previous is not None:
        since, label = previous, "last entry ran to %s" % pacific(previous)
    else:
        since, label = start, "no earlier entry, counted from midnight"
    parts = [BEGIN, "<!-- fm-stop-log:through=%d -->" % end,
             "## Daily entry, %s" % day.isoformat(),
             "Covers %s to %s." % (pacific(start), pacific(end))]
    sessions = sessions_for(observed, live, min(start, since), end)
    retained = set(prior_owners)
    if live is not None:
        retained.add(live)
    parts.extend("%s%s -->" % (owner_prefix, sid)
                 for sid in sorted(retained.difference(session.id for session in sessions)))
    if not sessions:
        parts.append("No helm session transcript covers this day, so the session, compact, "
                     "Stop and card fields cannot be derived.")
    for session in sessions:
        parts.append("%s%s -->" % (owner_prefix, session.id))
        parts += session_section(session, since, label, start, end, now,
                                 live == session.id)
    rows, notes = watcher_gaps(args.home, start, end, now)
    parts.append("### Main watcher gaps over %d s" % GAP_SECONDS)
    parts.append(table(["Start PT", "End PT", "Duration"], rows) if rows
                 else "None found in the watcher cycle log.")
    parts += notes
    parts.append(END)
    return "\n\n".join(parts)


def generated(text):
    _, begin, tail = text.partition(BEGIN)
    block, end, _ = tail.partition(END)
    return block if begin and end else ""


def update_cards(block, sessions, day, live, owner_prefix):
    start = midnight(day)
    end = midnight(day + datetime.timedelta(days=1))
    for session in sessions:
        section = "%s%s -->\n\n| Field | Value |" % (owner_prefix, session.id)
        before, marker, rest = block.partition(section)
        if not marker:
            return None
        marker_heading = "\n\n" + CARD_HEADING + "\n\n"
        fields, heading, card_table = rest.partition(marker_heading)
        if not heading or "\n\n" + owner_prefix in fields:
            return None
        _, separator, tail = card_table.partition("\n\n")
        replacement = "\n\n".join(card_section(session, start, end, live == session.id))
        block = before + marker + fields + "\n\n" + replacement + separator + tail
    return BEGIN + block + END


def merge(existing, day, block):
    if BEGIN in existing and END in existing:
        before, rest = existing.split(BEGIN, 1)
        return before + block + rest.split(END, 1)[1]
    if existing.strip():
        return existing.rstrip("\n") + "\n\n" + block + "\n"
    return (
        "# FirstMate stop log, %s\n\n"
        "Source scan of the helm session and the main watcher cycle log. "
        "Times are America/Los_Angeles (PT).\n\n%s\n" % (day.isoformat(), block)
    )


def write(path, text):
    descriptor, temp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".fm-stop-log.")
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(temp, path)
    except BaseException:
        os.unlink(temp)
        raise


def iso_time(text):
    when = datetime.datetime.fromisoformat(text)
    return (when if when.tzinfo else when.replace(tzinfo=PACIFIC)).timestamp()


def main(argv):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--home", required=True)
    parser.add_argument("--out-dir", required=True)
    dates = parser.add_mutually_exclusive_group()
    dates.add_argument("--date", type=datetime.date.fromisoformat)
    dates.add_argument("--catch-up-from", type=datetime.date.fromisoformat)
    parser.add_argument("--since", type=iso_time)
    args = parser.parse_args(argv)
    now = int(os.environ.get("FM_STOP_LOG_NOW") or time.time())
    today = datetime.datetime.fromtimestamp(now, PACIFIC).date()
    if args.date is not None and args.date > today:
        parser.error("--date is in the future")
    args.out_dir = os.path.abspath(args.out_dir)
    args.home = os.path.realpath(args.home)
    if not os.path.isdir(os.path.join(args.home, "state")):
        parser.error("--home has no state directory")
    if not os.path.isdir(args.out_dir):
        parser.error("--out-dir is not a directory")
    state = os.path.realpath(os.path.join(args.home, "state"))
    if os.path.commonpath([state, os.path.realpath(args.out_dir)]) == state:
        parser.error("--out-dir must be outside the home's state")
    live = helm.live_session_id(args.home)
    owner_prefix = "<!-- fm-stop-log:helm=%s " % hashlib.sha256(os.fsencode(args.home)).hexdigest()
    owner_line = re.compile(r"^" + re.escape(owner_prefix) + r"(\S+) -->$", re.M)
    owned = {live} if live else set()
    reports = {}
    for name in os.listdir(args.out_dir):
        match = LOG_NAME.fullmatch(name)
        if not match:
            continue
        try:
            report_day = datetime.datetime.strptime(match[1], "%Y%m%d").date()
        except ValueError:
            continue
        block = generated(read_text(os.path.join(args.out_dir, name)))
        reports[report_day] = block
        owned.update(sid for sid in owner_line.findall(block) if helm.SESSION_ID.fullmatch(sid))
    sessions = [helm.scan(path) for path in helm.home_transcripts(args.home, owned)]
    sessions = sorted((session for session in sessions if session.first is not None),
                      key=lambda session: session.first)
    catch_up = args.catch_up_from is not None
    yesterday = today - datetime.timedelta(days=1)
    first_day = args.catch_up_from or args.date or yesterday
    last_day = yesterday if catch_up else first_day
    revisions = {}
    if catch_up:
        for session in sessions:
            for card in session.cards:
                opened_day = datetime.datetime.fromtimestamp(card.opened, PACIFIC).date()
                if (opened_day <= last_day and reports.get(opened_day)
                        and card.outcome in ("answered", "dismissed")):
                    revisions.setdefault(opened_day, {})[session.id] = session
    day = min(first_day, min(revisions, default=first_day))
    while day <= last_day:
        following = day + datetime.timedelta(days=1)
        previous_block = reports.get(day, "")
        through = THROUGH.search(previous_block)
        incomplete = not through or int(through[1]) < midnight(following)
        if not catch_up or (day >= first_day and incomplete) or day in revisions:
            path = log_path(args.out_dir, day)
            existing = read_text(path)
            block = None
            if catch_up and day in revisions and (day < first_day or not incomplete):
                block = update_cards(previous_block, revisions[day].values(), day, live, owner_prefix)
            if block is None:
                prior_owners = set(owner_line.findall(previous_block)) & owned
                block = entry(args, day, now, live, sessions, owner_prefix, prior_owners)
            updated = merge(existing, day, block)
            if not catch_up or updated != existing:
                write(path, updated)
                print(path)
        day = following
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
