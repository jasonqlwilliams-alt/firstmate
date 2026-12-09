#!/usr/bin/env python3
"""Write daily Firstmate stop logs.

Usage:
  fm-stop-log.py --home <dir> --out-dir <dir>
                 [--date YYYY-MM-DD | --catch-up-from YYYY-MM-DD]
  fm-stop-log.py --home <dir> --out-dir <dir> --date YYYY-MM-DD
                 --backfill-compact [--backfill-allowlist FILE]

Writes <out-dir>/firstmate-stop-log-YYYYMMDD.md for one Pacific day (default:
yesterday) and prints its path. --catch-up-from fills missing or partial
entries from the given date through yesterday. The report directory must be
outside the checked home's state directory.

Sources: the helm's Claude records (bin/fm_helm_transcript.py) and the liveness
job's watcher samples. Before sampling began, gap estimates use the
home's watcher cycle log and live lock. Use --backfill-compact with the event's
Pacific date to select a QA-verified compact from <home>/config/stop-log-backfill.json
or --backfill-allowlist FILE. See docs/watcher-liveness.md for the allowlist format.
Backfilled rows survive report reruns.

The entry lives between marker comments. Running the same day again replaces
that entry, and anything else already in the file is kept as it is.

"New compacts since the last entry" counts from where the newest earlier entry
in <out-dir> stopped. With no earlier entry, counting starts at the day's midnight.

FM_STOP_LOG_NOW sets the current time in epoch seconds, for tests.
"""

import sys

sys.dont_write_bytecode = True

import argparse
import bisect
import datetime
import hashlib
import json
import os
import re
import subprocess
import tempfile
import time
import zoneinfo

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fm_helm_transcript as helm
from fm_watcher_samples import samples

PACIFIC = zoneinfo.ZoneInfo("America/Los_Angeles")
GAP_SECONDS = 300
SAMPLE_TOLERANCE = 15
BEGIN = "<!-- fm-stop-log:begin -->"
END = "<!-- fm-stop-log:end -->"
BACKFILL_BEGIN = "<!-- fm-stop-log:backfill -->"
BACKFILL_END = "<!-- fm-stop-log:backfill-end -->"
BACKFILL_ROW = re.compile(r"^\| `([0-9a-fA-F-]+)` \| ([^|]+?) \| ", re.M)
THROUGH = re.compile(r"<!-- fm-stop-log:through=(\d+) -->")
LOG_NAME = re.compile(r"firstmate-stop-log-(\d{8})\.md")
CARD_HEADING = "### Open human cards"
COMPACT_HEADING = "### New compacts"
GAP_HEADING = "### Main watcher gaps over %d s" % GAP_SECONDS
NO_TRANSCRIPT = ("No helm session transcript covers this day, so the session, compact, "
                 "Stop and card fields cannot be derived.")
UNVERIFIED_RECOVERY = "recovery unverified as of "
FIRST_HEALTHY = "first healthy sample"
PENDING_PROMPT = "A prompt is open now (card timing is unavailable)."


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
    restarts = set()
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
                if origin == "started":
                    restarts.add(start)
                after = fields.get("lock_after")
                age = fields.get("beacon_age", "")
                attributable = (after == fields["lock_before"]
                                or (after == "pid:none|identity:none" and fields.get("successor") == "none"))
                if attributable and age.isascii() and age.isdecimal() and int(age) != 999999:
                    last_beat = end - int(age)
                    if start <= last_beat <= end:
                        normal_exit = fields.get("exit_code") == "0" and int(age) <= GAP_SECONDS
                        cycles.append((start, end if normal_exit else last_beat, True))
                        continue
                cycles.append((start, start, False))
        except (KeyError, ValueError):
            continue
    return sorted(cycles), restarts


def live_cycle_start(home):
    """When the running watcher took its lock, or None if none is beating."""
    result = subprocess.run(
        ["bash", "-c", '''
          unset FM_ROOT FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE STATE
          export FM_HOME="$1"
          FM_WAKE_NO_MKDIR=1 . "$2/fm-wake-lib.sh"
          fm_watcher_healthy "$STATE" "$FM_HOME/bin/fm-watch.sh" "$3" "$FM_HOME" &&
            fm_path_mtime "$STATE/.watch.lock"
        ''', "_", home, helm.SCRIPT_DIR, str(GAP_SECONDS)],
        capture_output=True, text=True,
    )
    return int(result.stdout) if result.returncode == 0 else None


def watcher_gaps(cycles, live, now):
    """Gaps between confirmed watcher coverage intervals."""
    if not cycles:
        return []
    if live is not None:
        cycles = sorted([*cycles, (live, now, True)])
    gaps = []
    _, covered, known = cycles[0]
    for begin, finish, end_known in cycles[1:]:
        if begin - covered > GAP_SECONDS:
            gaps.append((covered, begin, known))
        covered, known = max((covered, known), (finish, end_known))
    if now - covered > GAP_SECONDS:
        gaps.append((covered, None, known))
    return gaps


def confirmed_restart(restarts, after, through):
    index = bisect.bisect_right(restarts, after)
    if index < len(restarts) and restarts[index] <= through:
        return restarts[index]
    return None


def sample_gaps(observations, now, initial_gap, restarts):
    gaps = []
    first = observations[0][0]
    previous = first
    gap_start, _, known = initial_gap or (None, None, False)
    for when, healthy, age in observations:
        restart = confirmed_restart(restarts, previous, when) if gap_start is not None else None
        if restart is not None:
            gaps.append((gap_start, restart, known, None))
            gap_start = None
        unsampled = (gap_start is None and restart is None
                     and when - previous > GAP_SECONDS + SAMPLE_TOLERANCE)
        if unsampled:
            gaps.append((previous, when, False, "next sample"))
        if healthy and (age is None or age <= GAP_SECONDS):
            if gap_start is not None:
                gaps.append((gap_start, when, known, FIRST_HEALTHY))
            gap_start = None
        elif gap_start is None:
            floor = when if unsampled else max(first, previous, restart or first)
            gap_start = floor if age is None else max(floor, when - age)
            known = not unsampled and age is not None and gap_start == when - age
        previous = when
    if gap_start is not None:
        restart = confirmed_restart(restarts, previous, now)
        if restart is not None or now - gap_start > GAP_SECONDS:
            gaps.append((gap_start, restart, known, None))
    elif gap_start is None and now - previous > GAP_SECONDS + SAMPLE_TOLERANCE:
        gaps.append((previous, None, False, None))
    return gaps


def watcher_history(home, cycles, restarts, now):
    boundary, observations = samples(home, now)
    live = live_cycle_start(home)
    if boundary is None or boundary > now:
        return [(*gap, None) for gap in watcher_gaps(cycles, live, now)], None, None
    older_cycles = [(begin, min(end, boundary), known) for begin, end, known in cycles
                    if begin < boundary]
    older_live = live if live is not None and live < boundary else None
    gaps = watcher_gaps(older_cycles, older_live, boundary)
    pending = gaps.pop() if gaps and gaps[-1][1] is None else None
    if not observations:
        return [(*gap, None) for gap in gaps], boundary, None
    if observations[0][0] != boundary:
        pending = None
    restarts = sorted(restarts | ({live} if live is not None else set()))
    gaps = [(*gap, None) for gap in gaps] + sample_gaps(observations, now, pending, restarts)
    return gaps, boundary, observations[0][0]


def gap_row(begin, finish, known, bound, now):
    start = pacific(begin)
    elapsed = duration((now if finish is None else finish) - begin)
    if finish is None:
        end = UNVERIFIED_RECOVERY + pacific(now)
    elif bound:
        end = "by %s (%s)" % (pacific(finish), bound)
    else:
        end = pacific(finish)
    return [start if known else "after %s (start unverified)" % start,
            end, elapsed if known and not bound else "up to " + elapsed]


def answered(card, current):
    if card.outcome == "open":
        return "still open" if current else "answer not recorded"
    prefix = {"dismissed": "dismissed without an answer, ",
              "abandoned": "never answered, its turn ended "}.get(card.outcome, "")
    return prefix + pacific(card.closed)


def cards_for_day(session, start, end):
    return [card for card in session.cards
            if card.opened < end and (card.closed is None or card.closed >= start)]


def card_section(session, start, end, current, blocked=False):
    cards = cards_for_day(session, start, end)
    pending = current and blocked and all(card.closed is not None for card in cards)
    rows = []
    for card in cards:
        close = card.closed if card.closed is not None else end if current else None
        elapsed = duration(max(0, close - card.opened)) if close is not None else "not recorded"
        rows.append(["[withheld]", pacific(card.opened), answered(card, current), elapsed])
    if rows and pending:
        rows.append(["[withheld]", "", PENDING_PROMPT, ""])
    return [CARD_HEADING, table(["Header", "Opened PT", "Answered PT", "Duration"], rows)
            if rows else PENDING_PROMPT if pending else "None."]


def session_section(session, since, since_label, start, end, now, current, archived, blocked=False):
    total = sum(1 for compact in session.compacts if compact[0] < end)
    new = [compact for compact in session.compacts if since <= compact[0] < end
           and (session.id, pacific(compact[0])) not in archived]
    parts = [table(["Field", "Value"], [
        ["Helm session id", "`%s`" % session.id],
        ["Total compact count", total],
        ["New compacts since the last entry", "%d (%s)" % (len(new), since_label)],
        ["Longest stretch with no Stop",
         longest_without_stop(session, start, end, now, current)],
    ])]
    parts.append(COMPACT_HEADING)
    parts.append(table(["Time PT", "Tokens before", "Tokens after"], [
        [pacific(when), tokens(before), tokens(after)] for when, before, after in new
    ]) if new else "None.")
    parts.extend(card_section(session, start, end, current, blocked))
    return parts


def report_window(args, day, now):
    start = midnight(day)
    end = min(midnight(day + datetime.timedelta(days=1)), now)
    previous = last_entry(args.out_dir, day)
    if previous is not None:
        since, label = previous, "last entry ran to %s" % pacific(previous)
    else:
        since, label = start, "no earlier entry, counted from midnight"
    return start, end, since, label


def entry(window, day, now, live, observed, owner_prefix, owners, prior_owners, cycles, gaps,
          boundary, first_sample, prompt, archived):
    start, end, since, label = window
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
        parts.append(NO_TRANSCRIPT)
    for session in sessions:
        if session.id in owners:
            parts.append("%s%s -->" % (owner_prefix, session.id))
        parts += session_section(session, since, label, start, end, now,
                                 live == session.id, archived, bool(prompt))
    if prompt and all(session.id != live for session in sessions):
        parts.extend([CARD_HEADING, PENDING_PROMPT])
    if prompt is None:
        parts.append("Prompt check unavailable.")
    rows = [gap_row(begin, finish, known, bound, now) for begin, finish, known, bound in gaps
            if begin < end and (finish is None or finish > start)
            and (now if finish is None else finish) - begin > GAP_SECONDS]
    parts.append(GAP_HEADING)
    parts.append(table(["Start PT", "End PT", "Duration"], rows) if rows
                 else "None found in the watcher cycle log." if boundary is None
                 else "None found in the available watcher observations.")
    if boundary is not None:
        parts.append("Watcher sample collection began at %s." % pacific(boundary))
        if first_sample != boundary and (first_sample is None or start < first_sample) and end > boundary:
            parts.append("Samples from the start of collection through %s are unavailable."
                         % pacific(first_sample or now))
    if boundary is None or start < boundary:
        parts.append("Gaps before sample collection are inferred from watcher cycles and the live lock.")
        if not cycles:
            parts.append("The watcher cycle log holds no usable rows, so earlier gaps cannot be derived.")
        elif cycles[0][0] > start:
            parts.append("The watcher cycle log starts at %s, so earlier gaps cannot be derived."
                         % pacific(cycles[0][0]))
    parts.append(END)
    return "\n\n".join(parts)


def generated(text):
    _, begin, tail = text.partition(BEGIN)
    block, end, _ = tail.partition(END)
    return block if begin and end else ""


def update_cards(block, sessions, window, now, live, owner_prefix, archived):
    start, end, since, label = window
    for session in sessions:
        owner = "%s%s -->" % (owner_prefix, session.id)
        section = "| Helm session id | `%s` |" % session.id
        before, marker, rest = block.partition(section)
        if not marker:
            block = block.replace(owner + "\n\n", "", 1).replace(NO_TRANSCRIPT + "\n\n", "", 1)
            block = block.replace(CARD_HEADING + "\n\n" + PENDING_PROMPT + "\n\n", "", 1)
            parts = [owner, *session_section(session, since, label, start, end, now,
                                             live == session.id, archived)]
            block = block.replace("\n\n" + GAP_HEADING, "\n\n" + "\n\n".join(parts)
                                  + "\n\n" + GAP_HEADING, 1)
            continue
        marker_heading = "\n\n" + CARD_HEADING + "\n\n"
        fields, heading, card_table = rest.partition(marker_heading)
        if not heading or "| Helm session id |" in fields:
            continue
        _, separator, tail = card_table.partition("\n\n")
        replacement = "\n\n".join(card_section(session, start, end, live == session.id))
        block = before + marker + fields + "\n\n" + replacement + separator + tail
    return block


def update_gaps(block, recoveries, start, end):
    for row, begin, finish, bound in recoveries:
        if begin >= end or finish <= start:
            continue
        status = re.escape(UNVERIFIED_RECOVERY) + r"[^\n]+"
        if not bound:
            status += r"|by [^\n|]+ \(" + FIRST_HEALTHY + r"\) \| [^\n]+"
        match = r"^\| " + re.escape(row[0] + " | ") + "(?:" + status + ")"
        if finish - begin > GAP_SECONDS:
            block = re.sub(match + "$", "| %s |" % " | ".join(row), block, count=1, flags=re.M)
        else:
            block = re.sub(match + r"\n", "", block, count=1, flags=re.M)
    return block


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


def archived_compacts(text):
    _, begin, tail = text.partition(BACKFILL_BEGIN)
    section, end, _ = tail.partition(BACKFILL_END)
    return BACKFILL_ROW.findall(section) if begin and end else []


def compact_already_reported(text, sid, stamp):
    if (sid, stamp) in archived_compacts(text):
        return True
    for section in generated(text).split("\n| Helm session id | "):
        if section.startswith("`%s` |\n" % sid):
            rows = section.partition("\n\n" + COMPACT_HEADING + "\n\n")[2].split("\n\n", 1)[0]
            if any(row.startswith("| %s | " % stamp) for row in rows.splitlines()):
                return True
    return False


def backfill_compact(args, parser, today):
    if args.date is None or args.date >= today:
        parser.error("--backfill-compact requires an explicit past --date")
    allowlist_path = args.backfill_allowlist
    if allowlist_path is None:
        allowlist_path = os.path.join(args.home, "config", "stop-log-backfill.json")
    try:
        with open(allowlist_path, encoding="utf-8") as handle:
            allowlist = json.load(handle)
    except FileNotFoundError:
        parser.error("backfill allowlist not found: %s" % allowlist_path)
    except (OSError, ValueError):
        parser.error("backfill allowlist must be a readable JSON object")
    if not isinstance(allowlist, dict):
        parser.error("backfill allowlist must be a JSON object")
    date_key = args.date.isoformat()
    if date_key not in allowlist:
        parser.error("backfill allowlist has no entry for %s" % date_key)
    event = allowlist[date_key]
    if not isinstance(event, dict):
        parser.error("backfill allowlist entry must contain session_id and time_pt")
    sid = event.get("session_id")
    if not isinstance(sid, str) or not helm.SESSION_ID.fullmatch(sid):
        parser.error("backfill allowlist entry requires a session UUID")
    sid = sid.lower()
    time_pt = event.get("time_pt")
    try:
        local_time = datetime.time.fromisoformat(time_pt)
    except (TypeError, ValueError):
        parser.error("backfill allowlist entry requires time_pt in HH:MM:SS format")
    if local_time.tzinfo is not None or local_time.isoformat(timespec="seconds") != time_pt:
        parser.error("backfill allowlist entry requires time_pt in HH:MM:SS format")
    when = datetime.datetime.combine(args.date, local_time, PACIFIC).timestamp()
    stamp = pacific(when)
    for name in os.listdir(args.out_dir):
        if LOG_NAME.fullmatch(name) and compact_already_reported(
                read_text(os.path.join(args.out_dir, name)), sid, stamp):
            return 0
    compacts = {(at, tokens(pre), tokens(post)) for path in helm.home_transcripts(args.home, {sid})
                for at, pre, post in helm.scan(path).compacts if when <= at < when + 1}
    if len(compacts) != 1:
        parser.error("the selected transcript does not contain a unique compact at that timestamp")
    _, pre, post = compacts.pop()
    columns = ["Helm session id", "Time PT", "Tokens before", "Tokens after"]
    path = log_path(args.out_dir, args.date)
    existing = read_text(path).rstrip("\n") or "# FirstMate stop log, %s" % args.date.isoformat()
    if archived_compacts(existing):
        parser.error("a different compact was already backfilled for that date")
    section = ["### Backfilled compacts", BACKFILL_BEGIN,
               table(columns, [["`%s`" % sid, stamp, pre, post]]), BACKFILL_END]
    write(path, existing + "\n\n" + "\n\n".join(section) + "\n")
    print(path)
    return 0


def write(path, text):
    descriptor, temp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".fm-stop-log.")
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(temp, path)
    except BaseException:
        os.unlink(temp)
        raise


def main(argv):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--home", required=True)
    parser.add_argument("--out-dir", required=True)
    dates = parser.add_mutually_exclusive_group()
    dates.add_argument("--date", type=datetime.date.fromisoformat)
    dates.add_argument("--catch-up-from", type=datetime.date.fromisoformat)
    parser.add_argument("--backfill-compact", action="store_true")
    parser.add_argument("--backfill-allowlist", metavar="FILE")
    args = parser.parse_args(argv)
    if args.backfill_allowlist is not None and not args.backfill_compact:
        parser.error("--backfill-allowlist requires --backfill-compact")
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
    if args.backfill_compact:
        return backfill_compact(args, parser, today)
    live = helm.live_session_id(args.home)
    owner_prefix = "<!-- fm-stop-log:helm=%s " % hashlib.sha256(os.fsencode(args.home)).hexdigest()
    owner_line = re.compile(r"^" + re.escape(owner_prefix) + r"(\S+) -->$", re.M)
    owned = {live} if live else set()
    reports = {}
    archived = set()
    for name in os.listdir(args.out_dir):
        match = LOG_NAME.fullmatch(name)
        if not match:
            continue
        try:
            report_day = datetime.datetime.strptime(match[1], "%Y%m%d").date()
        except ValueError:
            continue
        text = read_text(os.path.join(args.out_dir, name))
        archived.update(archived_compacts(text))
        block = generated(text)
        reports[report_day] = block
        owned.update(sid for sid in owner_line.findall(block) if helm.SESSION_ID.fullmatch(sid))
    scanned = [helm.scan(path) for path in helm.home_transcripts(args.home, owned)]
    sessions = sorted((session for session in scanned if session.first is not None),
                      key=lambda session: session.first)
    cycles, restarts = watcher_cycles(args.home)
    gaps, boundary, first_sample = watcher_history(args.home, cycles, restarts, now)
    recoveries = [(gap_row(begin, finish, known, bound, now), begin, finish, bound)
                  for begin, finish, known, bound in gaps if finish is not None]
    probe = subprocess.run(
        [os.path.join(helm.SCRIPT_DIR, "fm-watcher-liveness-probe.sh"), args.home],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    prompt = None if probe.returncode else probe.stdout.strip()
    catch_up = args.catch_up_from is not None
    yesterday = today - datetime.timedelta(days=1)
    first_day = args.catch_up_from or args.date or yesterday
    last_day = yesterday if catch_up else first_day
    revisions = {}
    gap_revisions = set()
    if catch_up:
        for report_day, block in reports.items():
            if not block or report_day > last_day:
                continue
            start = midnight(report_day)
            end = midnight(report_day + datetime.timedelta(days=1))
            closed = [session for session in sessions
                      if any(card.closed is not None for card in cards_for_day(session, start, end))]
            if closed:
                revisions[report_day] = closed
        if recoveries:
            gap_revisions = {date for date, block in reports.items()
                             if date <= last_day and (UNVERIFIED_RECOVERY in block or FIRST_HEALTHY in block)}
    repair_days = revisions.keys() | gap_revisions
    day = min(first_day, min(repair_days, default=first_day))
    while day <= last_day:
        following = day + datetime.timedelta(days=1)
        previous_block = reports.get(day, "")
        through = THROUGH.search(previous_block)
        incomplete = not through or int(through[1]) < midnight(following)
        rebuild = day >= first_day and (not catch_up or incomplete)
        if rebuild or day in repair_days:
            path = log_path(args.out_dir, day)
            existing = read_text(path)
            window = report_window(args, day, now)
            if rebuild:
                prior_owners = set(owner_line.findall(previous_block)) & owned
                block = entry(window, day, now, live, sessions, owner_prefix,
                              owned, prior_owners, cycles, gaps, boundary, first_sample,
                              prompt if day >= yesterday or prompt is None else "", archived)
                updated = merge(existing, day, block)
            else:
                block = previous_block
                if day in revisions:
                    block = update_cards(block, revisions[day], window, now, live, owner_prefix, archived)
                if day in gap_revisions:
                    block = update_gaps(block, recoveries, midnight(day), midnight(following))
                updated = merge(existing, day, BEGIN + block + END)
            if updated != existing or not catch_up:
                write(path, updated)
                print(path)
        day = following
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
