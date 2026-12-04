#!/usr/bin/env bash
# Remote-secondmate reply adapter for the generic process-event runner.
#
# Usage:
#   fm-procevent-remote-reply.sh arm <secondmate-id>
#   fm-procevent-remote-reply.sh handle <secondmate-id> <sequence> <result-file>
#   fm-procevent-remote-reply.sh autohandle <source-id> <sequence> <result-file>
#   fm-procevent-remote-reply.sh classify <result-file>
#   fm-procevent-remote-reply.sh terminal <result-file>
#   fm-procevent-remote-reply.sh self-announcing
#   fm-procevent-remote-reply.sh source-id <secondmate-id>
#   fm-procevent-remote-reply.sh retire <secondmate-id>
#
# `arm` registers one blocking, non-destructive delta source for the remote
# home's state/parent-replies.status log. The process-event runner owns blocking,
# capture, publication, and one machine-wide source owner. Each captured delta is
# terminal for that exact registration; `handle` validates and idempotently
# ingests it, registers the next cursor-anchored source, then acknowledges the
# captured generation. A continuity break is escalated and not re-armed.
#
# `autohandle` is the runner's own entry into that same `handle`: it takes the
# canonical source id instead of the secondmate id and is called by the runner
# right after capture, so applying a reply never depends on a handler
# remembering to run it. Ingesting a delta carries no judgement, so it belongs
# in code.
#
# `self-announcing` declares this adapter's one-announcement contract to the
# runner: every byte autohandle applies lands in the parent's state/<id>.status
# stream, whose ordinary signal-scan announcement is durable, so a fully
# autohandled capture needs - and gets - no `check` wake of its own. One remote
# note therefore produces exactly one firstmate wake, through the same signal
# classification a local secondmate's own status append gets, and a replayed
# capture whose every line is already mirrored (the at-most-once append) adds
# no bytes and stays completely quiet. Only a capture autohandle could NOT
# fully apply is published as a `check` wake for the manual handler, and
# running `handle` on that wake is idempotent.
#
# This channel is a status-stream MIRROR, not a correlated-reply channel. A local
# secondmate appends its whole status stream straight into the parent's
# state/<id>.status, and every parent consumer - the open-decision fold, wake
# classification, crew-state reconciliation, and pending-reply resolution - reads
# that one stream. A remote secondmate must present the same model, so ingest
# mirrors every content-bearing line at most once, omits blank separators, and
# leaves every semantic judgement to those same shared consumers. Correlation is
# a per-line property that fm-pending-reply-lib.sh consumes; it is never a gate
# on the stream. Gating on it here made a remote mate's own progress lines and
# newly raised decisions - which carry no corr= by contract - unrepresentable,
# and rejecting one of those lines prevented the cursor from advancing.
#
# What remains here is only what crossing a machine boundary genuinely adds:
#   - cursor continuity and identity (offset plus prefix digest)
#   - data/*.md pointers fetched through the path-confined remote file reader and
#     rewritten to their local copies, because the parent cannot read the remote
#     filesystem
#   - at-most-once append, because a captured generation can be replayed
#   - control-byte normalization, so content-bearing bytes from another machine
#     cannot make the parent's status file unsafe to read
#   - the caught-up watermark this channel publishes for
#     bin/fm-pending-reply-lib.sh, because a report that exists remotely but has
#     not been mirrored yet must not be mistaken for a report the mate never
#     wrote (see WINDOW_CLOSED_EMPTY below)
# Line framing and size bounding belong to bin/fm-remote-delta-read.sh, which
# delivers only whole lines and breaks continuity on an over-long one.
#
# Ingest holds the per-mate lock and marks the batch pending before publishing
# any of its status lines. It clears the marker after applying the batch and
# committing the cursor, so the restart pass cannot act on a partial batch.
# A matching ingestion receipt lets the source and `handle` finish an
# interrupted local commit from the batch start without replaying status lines
# or fetching documents again, including receipts from before pending markers.
# A receipt behind the current cursor is acknowledged only if local captures
# establish that its prefix is covered.
#
# Replay repairs a partial record by truncating the parent's live status log in
# place, so readers already past the fragment can miss the replayed record and a
# concurrent parent append can be lost.
# If the parent appends an unrelated status line to a torn mirrored save receipt
# before replay, the joined line is read as an unclear save and the unrelated
# line loses its separate record.
# If ingestion fails while fetching a document, a startup or spawn re-arm from
# the uncommitted cursor can capture an overlapping batch that ingestion
# rejects, and its wake can remain unacknowledged after the cursor advances
# past the capture's end.
# When overlap blocks receipt recovery, the capture stays unacknowledged for
# later handling even if the source is armed again.
# Forcing retirement of the reply source alone while an incomplete batch
# blocks restart can stall a re-armed source until teardown confirms the
# second mate has retired.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
INBOX="$STATE/procevent-inbox"
REMOTE_LOG='state/parent-replies.status'
WAIT_SECONDS=${FM_REMOTE_REPLY_WAIT_SECONDS:-55}
MAX_DOC_BYTES=${FM_REMOTE_REPLY_MAX_DOC_BYTES:-262144}
# fm-on.sh returns ssh's status unchanged, so 255 alone means unavailable
# transport or unknown remote completion. Any other nonzero status is the remote
# reader's own refusal and will not change on a retry.
SSH_UNAVAILABLE=255
DOCUMENT_LOCAL_FAILURE=2

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
CURSOR_DIR=$(secondmate_reply_path "$STATE")

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    die "no SHA-256 tool is available"
  fi
}

empty_hash() {
  local tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-empty-hash.XXXXXX") || return 1
  : > "$tmp"
  sha256_file "$tmp"
  rm -f -- "$tmp"
}

validate_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*) die "invalid secondmate id: $1" ;; esac
}

source_id() {
  validate_id "$1"
  printf 'remote-reply-%s\n' "$1"
}

ingest_receipt_path() { printf '%s/%s.%s.ingested\n' "$CURSOR_DIR" "$1" "$2"; }

read_cursor() { # <id>; sets CURSOR_OFFSET and CURSOR_HASH
  local id=$1 path offset hash schema
  path=$(secondmate_reply_cursor_path "$STATE" "$id")
  CURSOR_OFFSET=0
  CURSOR_HASH=$(empty_hash) || die "cannot establish the empty cursor hash"
  [ -e "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || die "reply cursor is unsafe: $path"
  schema=$(sed -n 's/^schema=//p' "$path")
  offset=$(sed -n 's/^offset=//p' "$path")
  hash=$(sed -n 's/^prefix_sha256=//p' "$path")
  [ "$schema" = fm-remote-reply-cursor.v1 ] || die "reply cursor has an incompatible schema: $path"
  case "$offset" in ''|*[!0-9]*) die "reply cursor has an invalid offset: $path" ;; esac
  case "$hash" in *[!A-Fa-f0-9]*|'') die "reply cursor has an invalid hash: $path" ;; esac
  [ "${#hash}" -eq 64 ] || die "reply cursor has an invalid hash length: $path"
  CURSOR_OFFSET=$offset
  CURSOR_HASH=$(printf '%s' "$hash" | tr 'A-F' 'a-f')
}

write_cursor() { # <id> <offset> <hash>
  local id=$1 offset=$2 hash=$3 path tmp
  mkdir -p "$CURSOR_DIR" || return 1
  chmod 700 "$CURSOR_DIR" 2>/dev/null || true
  path=$(secondmate_reply_cursor_path "$STATE" "$id")
  [ ! -L "$path" ] || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.cursor.XXXXXX") || return 1
  {
    printf 'schema=fm-remote-reply-cursor.v1\n'
    printf 'offset=%s\n' "$offset"
    printf 'prefix_sha256=%s\n' "$hash"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$path"
}

ingest_receipt_matches() { # <id> <sequence> <result>
  local path stored actual count
  path=$(ingest_receipt_path "$1" "$2")
  [ -e "$path" ] || [ -L "$path" ] || return 1
  [ -f "$path" ] && [ ! -L "$path" ] || die "remote reply ingestion receipt is unsafe: $path"
  count=$(grep -c '^result_sha256=' "$path" 2>/dev/null || true)
  [ "$count" -eq 1 ] || die "remote reply ingestion receipt is malformed: $path"
  stored=$(sed -n 's/^result_sha256=//p' "$path")
  case "$stored" in *[!A-Fa-f0-9]*|'') die "remote reply ingestion receipt is malformed: $path" ;; esac
  [ "${#stored}" -eq 64 ] || die "remote reply ingestion receipt is malformed: $path"
  actual=$(sha256_file "$3") || die "cannot hash remote reply result"
  [ "$stored" = "$actual" ] || die "remote reply generation conflicts with its ingestion receipt"
}

write_ingest_receipt() { # <id> <sequence> <result>
  local id=$1 seq=$2 result=$3 path tmp hash
  mkdir -p "$CURSOR_DIR" || return 1
  chmod 700 "$CURSOR_DIR" 2>/dev/null || true
  path=$(ingest_receipt_path "$id" "$seq")
  if [ -e "$path" ] || [ -L "$path" ]; then
    ingest_receipt_matches "$id" "$seq" "$result"
    return $?
  fi
  hash=$(sha256_file "$result") || return 1
  tmp=$(umask 077; mktemp "$CURSOR_DIR/.ingested.XXXXXX") || return 1
  printf 'result_sha256=%s\n' "$hash" > "$tmp" \
    || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  if ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

result_field() { # <result> <field>
  LC_ALL=C awk -v prefix="$2=" '
    $0 == "" { exit }
    index($0, prefix) == 1 { count++; value = substr($0, length(prefix) + 1) }
    END {
      if (count != 1) exit 1
      print value
    }
  ' "$1"
}

result_payload() { # <result>
  local blank
  blank=$(LC_ALL=C awk '$0 == "" { print NR; exit }' "$1")
  [ -n "$blank" ] || return 1
  tail -n "+$((blank + 1))" "$1"
}

classify_result() {
  local file=$1 schema status
  [ -f "$file" ] && [ ! -L "$file" ] || { printf 'malformed\n'; return 0; }
  schema=$(result_field "$file" schema 2>/dev/null || true)
  status=$(result_field "$file" status 2>/dev/null || true)
  [ "$schema" = fm-remote-delta.v1 ] || { printf 'malformed\n'; return 0; }
  case "$status" in
    delta) printf 'delta\n' ;;
    continuity-broken) printf 'continuity-broken\n' ;;
    *) printf 'malformed\n' ;;
  esac
}

remote_route_exists() {
  local id=$1 remote
  remote=$(secondmate_registry_field "$DATA/secondmates.md" "$id" remote 2>/dev/null || true)
  [ "$remote" = 1 ] || die "secondmate $id is not a configured remote route"
}

cmd_arm_locked() {
  local id=${1:-} sid
  validate_id "$id"
  remote_route_exists "$id"
  read_cursor "$id"
  sid=$(source_id "$id")
  "$SCRIPT_DIR/fm-procevent.sh" register remote-reply "$sid" -- \
    "$SCRIPT_DIR/fm-procevent-remote-reply.sh" source "$id" || return 1
  printf 'armed: %s offset=%s\n' "$sid" "$CURSOR_OFFSET"
}

cmd_arm() {
  local id=${1:-} lock
  validate_id "$id"
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  (
    fm_lock_acquire_wait "$lock" || die "cannot lock remote reply lifecycle for $id"
    trap 'fm_lock_release "$lock"' EXIT
    cmd_arm_locked "$id"
  )
}

# The reader's exit when its wait window closed with no complete new line. That
# is the one moment this channel can prove it is not behind: the window opened
# with the remote log matching the committed cursor exactly (any pending bytes
# would have returned a delta at once), so the parent had read that log through
# its end at window START. The window start, not its close, is therefore the
# honest watermark, and bin/fm-pending-reply-lib.sh consumes it so a missing
# correlated report is judged only against a channel known to have caught up.
WINDOW_CLOSED_EMPTY=75

cmd_source() {
  local id=${1:-} started cursor rc=0
  validate_id "$id"
  cursor=$(read_poll_cursor "$id") || return 1
  read -r CURSOR_OFFSET CURSOR_HASH <<< "$cursor"
  started=$(fm_pending_reply_now)
  "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-delta-read.sh \
    "$REMOTE_LOG" "$CURSOR_OFFSET" "$CURSOR_HASH" "$WAIT_SECONDS" < /dev/null || rc=$?
  if [ "$rc" -eq "$WINDOW_CLOSED_EMPTY" ]; then
    fm_pending_reply_note_remote_channel_caught_up "$STATE" "$id" "$started" || true
  fi
  return "$rc"
}

safe_doc_path() {
  case "$1" in
    data/*.md) ;;
    *) return 1 ;;
  esac
  case "/$1/" in */../*|*/./*) return 1 ;; esac
  case "$1" in *'//'*) return 1 ;; esac
  return 0
}

# Fetch one referenced remote document. Returns 0 on success, 1 when the remote
# reader refused the path or size, DOCUMENT_LOCAL_FAILURE when local storage
# failed, and SSH_UNAVAILABLE when transport completion is unknown.
fetch_document() { # <id> <remote-relative> <result-var>
  local id=$1 rel=$2 result_var=$3 base destination parent parent_real tmp local_rel rc=0
  safe_doc_path "$rel" || return 1
  base="$DATA/remote-secondmates/$id"
  destination="$base/$rel"
  parent=$(dirname "$destination")
  mkdir -p "$parent" || return "$DOCUMENT_LOCAL_FAILURE"
  [ ! -L "$base" ] && [ ! -L "$parent" ] || return "$DOCUMENT_LOCAL_FAILURE"
  parent_real=$(CDPATH='' cd -- "$parent" 2>/dev/null && pwd -P) || return "$DOCUMENT_LOCAL_FAILURE"
  case "$parent_real" in "$base"|"$base"/*) ;; *) return "$DOCUMENT_LOCAL_FAILURE" ;; esac
  [ ! -L "$destination" ] || return "$DOCUMENT_LOCAL_FAILURE"
  tmp=$(umask 077; mktemp "$parent/.remote-doc.XXXXXX") || return "$DOCUMENT_LOCAL_FAILURE"
  "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-file.sh get "$rel" "$MAX_DOC_BYTES" < /dev/null > "$tmp" || rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f -- "$tmp"
    [ "$rc" -ne "$SSH_UNAVAILABLE" ] || return "$SSH_UNAVAILABLE"
    return 1
  fi
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return "$DOCUMENT_LOCAL_FAILURE"; }
  mv -f -- "$tmp" "$destination" || { rm -f -- "$tmp"; return "$DOCUMENT_LOCAL_FAILURE"; }
  local_rel="data/remote-secondmates/$id/$rel"
  printf -v "$result_var" '%s' "$local_rel"
}

# The one adaptation a machine boundary forces on the mirrored bytes: NUL and
# every other C0 control except tab and newline, plus DEL, become '?'. Printable
# ASCII and every high byte pass through untouched, so ordinary UTF-8 notes
# mirror exactly as a local secondmate would have written them. Newlines remain
# framing rather than payload bytes, and blank separators are not carried into
# the parent status stream.
normalize_payload() { # <source>
  LC_ALL=C tr '\000-\010\013-\037\177' '?' < "$1"
}

discard_torn_status_tail() {
  perl -MFcntl=:DEFAULT,:seek -e '
    sysopen(my $status, $ARGV[0], O_RDWR | O_NOFOLLOW) or exit 1;
    -f $status or exit 1;
    my $end = sysseek($status, 0, SEEK_END);
    defined($end) or exit 1;
    my $offset = $end;
    while ($offset > 0) {
      my $length = $offset > 4096 ? 4096 : $offset;
      $offset -= $length;
      defined(sysseek($status, $offset, SEEK_SET)) or exit 1;
      my $read = sysread($status, my $bytes, $length);
      defined($read) && $read == $length or exit 1;
      my $newline = rindex($bytes, "\n");
      next if $newline < 0;
      $offset += $newline + 1;
      last;
    }
    exit 0 if $offset == $end;
    my @current = stat($status);
    @current && $current[7] == $end && truncate($status, $offset) && close($status) or exit 1;
  ' -- "$1"
}

# The one place a line enters the parent status stream. A captured generation can
# be replayed, so every append - a mirrored line or an escalation this adapter
# raises itself - is at most once on exact bytes.
# Returns 0 appended, 1 already present, 2 the append could not be completed.
append_status_once() { # <status-file> <line>
  local file=$1 line=$2 last_byte grep_rc=0
  if [ -e "$file" ] || [ -L "$file" ]; then
    [ -f "$file" ] && [ ! -L "$file" ] || return 2
    if [ -s "$file" ]; then
      last_byte=$(set -o pipefail; tail -c 1 -- "$file" | LC_ALL=C od -An -tu1) || return 2
      [ -n "$last_byte" ] || return 2
      if [ "$last_byte" -ne 10 ]; then
        discard_torn_status_tail "$file" || return 2
      fi
    fi
    LC_ALL=C grep -aFqx -- "$line" "$file" || grep_rc=$?
    case "$grep_rc" in
      0) return 1 ;;
      1) ;;
      *) return 2 ;;
    esac
  fi
  printf '%s\n' "$line" >> "$file" || return 2
  return 0
}

ingest_cursor_at() { # <offset> <hash>
  [ "$CURSOR_OFFSET" -eq "$1" ] && [ "$CURSOR_HASH" = "$2" ]
}

commit_ingest() { # <id> <from-offset> <from-hash> <to-offset> <to-hash> [owned-pending-marker]
  local id=$1 from=$2 from_hash=$3 to=$4 to_hash=$5 pending=${6:-}
  if ! ingest_cursor_at "$to" "$to_hash"; then
    ingest_cursor_at "$from" "$from_hash" || die "result does not continue the current cursor for $id"
    write_cursor "$id" "$to" "$to_hash" || die "cannot commit remote reply cursor"
    CURSOR_OFFSET=$to
    CURSOR_HASH=$to_hash
  fi
  if [ -n "$pending" ]; then
    rm -f -- "$pending" || die "cannot clear pending remote reply ingest for $id"
  fi
}

read_delta_bounds() { # <result>; sets DELTA_FROM, DELTA_FROM_HASH, DELTA_TO, DELTA_TO_HASH
  local result=$1 offset_pattern='^(0|[1-9][0-9]*)$' hash_pattern='^[a-f0-9]{64}$'
  [ "$(classify_result "$result")" = delta ] &&
    [ "$(result_field "$result" path)" = "$REMOTE_LOG" ] || return 1
  DELTA_FROM=$(result_field "$result" from_offset) &&
    DELTA_FROM_HASH=$(result_field "$result" from_prefix_sha256) &&
    DELTA_TO=$(result_field "$result" to_offset) &&
    DELTA_TO_HASH=$(result_field "$result" to_prefix_sha256) || return 1
  [[ "$DELTA_FROM" =~ $offset_pattern && "$DELTA_TO" =~ $offset_pattern &&
    "$DELTA_FROM_HASH" =~ $hash_pattern && "$DELTA_TO_HASH" =~ $hash_pattern ]] &&
    [ "$DELTA_FROM" -lt "$DELTA_TO" ]
}

read_receipted_capture() { # <id> <inbox-result>
  local id=$1 result=$2 seq=${2%.result}
  seq=${seq##*.}
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  [ -f "$result" ] && [ ! -L "$result" ] || return 1
  # A damaged receipt remains for its own handler to diagnose.
  (ingest_receipt_matches "$id" "$seq" "$result") 2>/dev/null &&
    read_delta_bounds "$result"
}

read_poll_cursor() ( # <id>
  local id=$1 lock sid pending owner result best_to best_hash
  lock=$(secondmate_reply_ingest_lock_path "$STATE" "$id")
  fm_lock_acquire_wait "$lock" || die "cannot lock remote reply ingest for $id"
  trap 'fm_lock_release "$lock"' EXIT
  read_cursor "$id"
  if [ -d "$INBOX" ] && [ ! -L "$INBOX" ]; then
    sid=$(source_id "$id")
    pending=$(secondmate_reply_ingest_pending_path "$STATE" "$id")
    # Use the furthest receipt from this start so an overlapping shorter
    # receipt cannot strand the cursor inside the longer one.
    while :; do
      best_to=-1
      owner=''
      if [ -e "$pending" ] || [ -L "$pending" ]; then
        owner=$(readlink "$pending") || break
      fi
      for result in "$INBOX/$sid".*.result; do
        if [ -f "${result%.result}.handled" ] && [ ! -L "${result%.result}.handled" ]; then
          continue
        fi
        read_receipted_capture "$id" "$result" || continue
        if [ -n "$owner" ]; then
          [ "$owner" = "$DELTA_TO:$DELTA_TO_HASH" ] || continue
          ingest_cursor_at "$DELTA_TO" "$DELTA_TO_HASH" ||
            ingest_cursor_at "$DELTA_FROM" "$DELTA_FROM_HASH" || continue
        else
          ingest_cursor_at "$DELTA_FROM" "$DELTA_FROM_HASH" || continue
        fi
        [ "$DELTA_TO" -gt "$best_to" ] || continue
        best_to=$DELTA_TO
        best_hash=$DELTA_TO_HASH
      done
      [ "$best_to" -ge 0 ] || break
      commit_ingest "$id" "$CURSOR_OFFSET" "$CURSOR_HASH" "$best_to" "$best_hash" "${owner:+$pending}"
    done
  fi
  printf '%s %s\n' "$CURSOR_OFFSET" "$CURSOR_HASH"
)

receipt_lineage_edges() { # <id> <source-id> <minimum-end-offset>
  local id=$1 sid=$2 minimum=$3 result seq
  for result in "$INBOX/$sid".*.result; do
    read_receipted_capture "$id" "$result" || continue
    [ "$DELTA_TO" -gt "$minimum" ] || continue
    seq=${result%.result}
    printf '%s %s %s %s %s\n' "$DELTA_TO" "$DELTA_TO_HASH" "$DELTA_FROM" "$DELTA_FROM_HASH" "${seq##*.}"
  done
}

receipt_cursor_covers() { # <id> <result> <from-offset> <from-hash> <to-offset> <to-hash>
  local id=$1 result=$2 from=$3 from_hash=$4 to=$5 to_hash=$6 sid witness bytes payload_hash
  [ -d "$INBOX" ] && [ ! -L "$INBOX" ] || return 1
  sid=$(source_id "$id")
  bytes=$((to - from))
  payload_hash=$(result_field "$result" payload_sha256) || return 1
  # Walk backward from the committed cursor by exact offset/digest pairs.
  # An overlapping capture from the same start can also prove coverage
  # through the bytes it shares with the receipt.
  while IFS= read -r witness; do
    [ "$witness" != boundary ] || return 0
    [ "$(result_field "$result" payload_bytes)" = "$bytes" ] || continue
    if [ "$(result_payload "$INBOX/$sid.$witness.result" | head -c "$bytes" | sha256_file /dev/stdin)" = "$payload_hash" ]; then
      return 0
    fi
  done < <(
    receipt_lineage_edges "$id" "$sid" "$to" | LC_ALL=C sort -k1,1nr |
      LC_ALL=C awk -v cursor="$CURSOR_OFFSET:$CURSOR_HASH" -v start="$from:$from_hash" -v end="$to:$to_hash" '
        BEGIN { covered[cursor] = 1 }
        ($1 ":" $2) in covered {
          predecessor = $3 ":" $4
          if (predecessor == end) { print "boundary"; exit }
          covered[predecessor] = 1
          if (predecessor == start) print $5
        }
      '
  )
  return 1
}

cmd_ingest() (
  local id=${1:-} result=${2:-} seq=${3:-} class payload normalized_payload schema path from to from_hash to_hash payload_hash payload_bytes reason
  local actual_bytes actual_hash line doc local_doc rewritten appended=0 lock='' pending status_file tmp
  local fetch_rc append_rc undelivered='' payload_end=$'\034' payload_read=0
  validate_id "$id"
  [ -f "$result" ] && [ ! -L "$result" ] || die "result file is unavailable or unsafe: $result"
  class=$(classify_result "$result")
  [ "$class" != malformed ] || die "remote reply result is malformed"
  schema=$(result_field "$result" schema) || die "result schema is ambiguous"
  path=$(result_field "$result" path) || die "result path is ambiguous"
  from=$(result_field "$result" from_offset) || die "result start offset is ambiguous"
  to=$(result_field "$result" to_offset) || die "result end offset is ambiguous"
  from_hash=$(result_field "$result" from_prefix_sha256) || die "result start hash is ambiguous"
  to_hash=$(result_field "$result" to_prefix_sha256) || die "result end hash is ambiguous"
  payload_hash=$(result_field "$result" payload_sha256) || die "result payload hash is ambiguous"
  payload_bytes=$(result_field "$result" payload_bytes) || die "result payload size is ambiguous"
  reason=$(result_field "$result" reason) || die "result reason is ambiguous"
  [ "$schema" = fm-remote-delta.v1 ] && [ "$path" = "$REMOTE_LOG" ] || die "result identifies the wrong source"
  case "$from$to$payload_bytes" in *[!0-9]*) die "result carries a nonnumeric size or offset" ;; esac
  for hash in "$from_hash" "$to_hash" "$payload_hash"; do
    case "$hash" in *[!A-Fa-f0-9]*|'') die "result carries an invalid SHA-256 value" ;; esac
    [ "${#hash}" -eq 64 ] || die "result carries an invalid SHA-256 length"
  done
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-remote-reply-ingest.XXXXXX") || die "cannot create ingest staging directory"
  trap 'if [ -n "$lock" ]; then fm_lock_release "$lock"; fi; rm -rf -- "$tmp"' EXIT
  payload="$tmp/payload"
  result_payload "$result" > "$payload" || die "cannot read remote reply payload"
  actual_bytes=$(LC_ALL=C wc -c < "$payload") || die "cannot measure remote reply payload"
  actual_hash=$(set -o pipefail; sha256_file "$payload") || die "cannot hash remote reply payload"
  [ "$actual_bytes" -eq "$payload_bytes" ] && [ "$actual_hash" = "$payload_hash" ] \
    || die "result payload bytes do not match its committed digest"
  normalized_payload=$(normalize_payload "$payload" && printf '%s' "$payload_end") \
    || die "cannot normalize remote reply payload"
  if [ "$class" = delta ]; then
    [[ "$normalized_payload" == *$'\n'"$payload_end" ]] || die "delta result has no complete payload"
  fi
  status_file="$STATE/$id.status"
  mkdir -p "$STATE" || die "cannot create parent state directory"
  [ ! -L "$status_file" ] || die "parent status log is a symlink"
  lock=$(secondmate_reply_ingest_lock_path "$STATE" "$id")
  fm_lock_acquire_wait "$lock" || die "cannot lock remote reply ingest for $id"
  read_cursor "$id"
  ingest_cursor_at "$to" "$to_hash" || ingest_cursor_at "$from" "$from_hash" \
    || die "result does not continue the current cursor for $id"
  if [ "$class" = continuity-broken ]; then
    line="blocked [key=remote-reply-continuity-$id]: remote reply continuity broke for $id ($reason)"
    append_rc=0
    append_status_once "$status_file" "$line" || append_rc=$?
    [ "$append_rc" -ne 2 ] || die "cannot append continuity escalation"
    printf 'continuity-broken: %s (%s)\n' "$id" "$reason"
    return 3
  fi
  pending=$(secondmate_reply_ingest_pending_path "$STATE" "$id")
  if [ -e "$pending" ] || [ -L "$pending" ]; then
    [ "$(readlink "$pending")" = "$to:$to_hash" ] \
      || die "another remote reply delta is incomplete for $id"
  else
    ln -s -- "$to:$to_hash" "$pending" \
      || die "cannot mark remote reply ingest pending for $id"
  fi
  while IFS= read -r line; do
    if [ "$line" = "$payload_end" ]; then
      payload_read=1
      break
    fi
    [ -n "$line" ] || continue
    rewritten=$line
    while IFS= read -r doc; do
      [ -n "$doc" ] || continue
      fetch_rc=0
      fetch_document "$id" "$doc" local_doc || fetch_rc=$?
      if [ "$fetch_rc" -eq 1 ]; then
        # The remote reader refused this document and always will. Mirror the
        # mate's line with its own pointer intact rather than inventing a local
        # path or stalling the stream, and name the gap once for this delta.
        undelivered="${undelivered}${undelivered:+, }$doc"
        continue
      fi
      [ "$fetch_rc" -ne "$SSH_UNAVAILABLE" ] \
        || die "remote transport was unavailable while fetching $doc"
      [ "$fetch_rc" -eq 0 ] \
        || die "could not store referenced remote document: $doc"
      rewritten=${rewritten//"$doc"/"$local_doc"}
    done < <(printf '%s\n' "$line" | grep -Eo 'data/[A-Za-z0-9._/-]+\.md' | awk '!seen[$0]++')
    append_rc=0
    append_status_once "$status_file" "$rewritten" || append_rc=$?
    [ "$append_rc" -ne 2 ] || die "cannot append remote reply"
    [ "$append_rc" -ne 0 ] || appended=$((appended + 1))
  done <<< "$normalized_payload"
  [ "$payload_read" -eq 1 ] || die "cannot read complete remote reply payload"
  if [ -n "$undelivered" ]; then
    line="blocked [key=remote-reply-document-$id]: remote documents did not transfer for $id ($undelivered)"
    append_rc=0
    append_status_once "$status_file" "$line" || append_rc=$?
    [ "$append_rc" -ne 2 ] || die "cannot append document escalation"
    [ "$append_rc" -ne 0 ] || appended=$((appended + 1))
  fi
  while IFS= read -r corr; do
    [ -n "$corr" ] || continue
    fm_pending_reply_try_resolve "$STATE" "$corr" "$status_file" >/dev/null 2>&1 || true
  done < <(grep -Eo 'corr=[A-Fa-f0-9]{16}' <<< "$normalized_payload" | cut -d= -f2- | tr 'A-F' 'a-f' | awk '!seen[$0]++')
  if [ -n "$seq" ]; then
    write_ingest_receipt "$id" "$seq" "$result" \
      || die "cannot commit remote reply ingestion receipt"
  fi
  commit_ingest "$id" "$from" "$from_hash" "$to" "$to_hash" "$pending"
  printf 'ingested: %s appended=%s offset=%s\n' "$id" "$appended" "$to"
)

finish_receipted_ingest() ( # <id> <result>
  local id=$1 result=$2 lock pending from from_hash to to_hash
  read_delta_bounds "$result" || die "receipted result does not describe a valid delta"
  from=$DELTA_FROM from_hash=$DELTA_FROM_HASH to=$DELTA_TO to_hash=$DELTA_TO_HASH
  lock=$(secondmate_reply_ingest_lock_path "$STATE" "$id")
  fm_lock_acquire_wait "$lock" || die "cannot lock remote reply ingest for $id"
  trap 'fm_lock_release "$lock"' EXIT
  read_cursor "$id"
  pending=$(secondmate_reply_ingest_pending_path "$STATE" "$id")
  if [ "$(readlink "$pending" 2>/dev/null)" = "$to:$to_hash" ]; then
    commit_ingest "$id" "$from" "$from_hash" "$to" "$to_hash" "$pending"
  elif [ "$CURSOR_OFFSET" -eq "$to" ]; then
    ingest_cursor_at "$to" "$to_hash" || die "result does not match the current cursor for $id"
  elif [ "$CURSOR_OFFSET" -lt "$to" ]; then
    [ ! -e "$pending" ] && [ ! -L "$pending" ] \
      || die "another remote reply delta is incomplete for $id"
    commit_ingest "$id" "$from" "$from_hash" "$to" "$to_hash"
  else
    receipt_cursor_covers "$id" "$result" "$from" "$from_hash" "$to" "$to_hash" \
      || die "current cursor does not cover the receipted prefix for $id"
  fi
  printf 'ingested: %s appended=0 offset=%s\n' "$id" "$to"
)

cmd_handle_locked() {
  local id=${1:-} seq=${2:-} result=${3:-} sid class rc=0
  validate_id "$id"
  case "$seq" in ''|*[!0-9]*) die "sequence must be a nonnegative integer" ;; esac
  sid=$(source_id "$id")
  class=$(classify_result "$result")
  [ "$class" != malformed ] || die "remote reply result is malformed"
  if ingest_receipt_matches "$id" "$seq" "$result"; then
    finish_receipted_ingest "$id" "$result" || rc=$?
  else
    cmd_ingest "$id" "$result" "$seq" || rc=$?
  fi
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then
    return "$rc"
  fi
  if [ "$class" = delta ]; then
    cmd_arm_locked "$id" || return 1
  fi
  "$SCRIPT_DIR/fm-procevent.sh" handled "$sid" "$seq" || return 1
  return "$rc"
}

# The runner's entry into cmd_handle, keyed by canonical source id. An escalated
# continuity break is fully handled too, so its distinct exit 3 is a success
# here; only a genuine handling failure leaves the result for the handler.
cmd_autohandle() {
  local sid=${1:-} seq=${2:-} result=${3:-} id rc=0
  case "$sid" in
    remote-reply-?*) id=${sid#remote-reply-} ;;
    *) die "not a remote reply source: $sid" ;;
  esac
  validate_id "$id"
  [ "$(source_id "$id")" = "$sid" ] || die "source id does not identify one secondmate: $sid"
  cmd_handle "$id" "$seq" "$result" || rc=$?
  [ "$rc" -eq 3 ] && rc=0
  return "$rc"
}

cmd_handle() {
  local id=${1:-} lock
  validate_id "$id"
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  (
    fm_lock_acquire_wait "$lock" || die "cannot lock remote reply lifecycle for $id"
    trap 'fm_lock_release "$lock"' EXIT
    cmd_handle_locked "$@"
  )
}

retirement_capture_scan() {
  local id=$1 sid inbox path base seq pending=0
  sid=$(source_id "$id")
  inbox="$INBOX"
  [ -e "$inbox" ] || return 1
  [ -d "$inbox" ] && [ ! -L "$inbox" ] || die "remote reply inbox is unsafe"
  for path in "$inbox/$sid".*.result "$inbox/$sid".*.adapter "$inbox/$sid".*.handled; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    [ -f "$path" ] && [ ! -L "$path" ] || die "remote reply capture is unsafe: $path"
  done
  for path in "$inbox/$sid".*.result; do
    [ -e "$path" ] || continue
    base=${path%.result}
    seq=${base##*.}
    case "$seq" in ''|*[!0-9]*) die "remote reply capture has an invalid generation: $path" ;; esac
    [ -f "$base.adapter" ] && [ ! -L "$base.adapter" ] \
      || die "remote reply capture has no safe adapter record: $path"
    [ -e "$base.handled" ] || pending=$((pending + 1))
  done
  RETIREMENT_PENDING=$pending
  RETIREMENT_INBOX=$inbox
  return 0
}

cmd_retire_quiesce_locked() {
  local id=${1:-} force=${2:-} sid
  validate_id "$id"
  [ -z "$force" ] || [ "$force" = --force ] || die "invalid retirement option: $force"
  sid=$(source_id "$id")
  "$SCRIPT_DIR/fm-procevent.sh" retire "$sid" || return 1
  RETIREMENT_PENDING=0
  retirement_capture_scan "$id" || true
  if [ "$force" != --force ] && [ "$RETIREMENT_PENDING" -gt 0 ]; then
    die "remote reply retirement refused with $RETIREMENT_PENDING unhandled captured result(s)"
  fi
}

cmd_retire_finalize_locked() {
  local id=${1:-} force=${2:-} sid path
  validate_id "$id"
  [ -z "$force" ] || [ "$force" = --force ] || die "invalid retirement option: $force"
  sid=$(source_id "$id")
  RETIREMENT_PENDING=0
  if retirement_capture_scan "$id"; then
    if [ "$force" != --force ] && [ "$RETIREMENT_PENDING" -gt 0 ]; then
      die "remote reply retirement refused with $RETIREMENT_PENDING unhandled captured result(s)"
    fi
    if [ "$force" = --force ]; then
      for path in "$RETIREMENT_INBOX/$sid".*.result "$RETIREMENT_INBOX/$sid".*.adapter "$RETIREMENT_INBOX/$sid".*.handled; do
        [ -e "$path" ] || continue
        rm -f -- "$path" || die "cannot discard remote reply capture: $path"
      done
    fi
  fi
  rm -f -- "$(secondmate_reply_cursor_path "$STATE" "$id")"
  rm -f -- "$CURSOR_DIR/$id".*.ingested
  rm -f -- "$(fm_pending_reply_remote_channel_watermark_path "$STATE" "$id")"
}

cmd_retire() {
  local id=${1:-} force=${2:-} lock
  validate_id "$id"
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  (
    fm_lock_acquire_wait "$lock" || die "cannot lock remote reply lifecycle for $id"
    trap 'fm_lock_release "$lock"' EXIT
    cmd_retire_quiesce_locked "$id" "$force" || return 1
    cmd_retire_finalize_locked "$id" "$force"
  )
}

require_parent_lifecycle_lock() {
  local id=$1 lock owner pid
  lock=$(secondmate_reply_lifecycle_lock_path "$STATE" "$id")
  if [ -L "$lock" ]; then
    owner=$(fm_lock_link_owner "$lock" 2>/dev/null || true)
    [ -n "$owner" ] || die "remote reply lifecycle lock ownership is invalid"
  else
    owner=$lock
  fi
  pid=$(cat "$owner/pid" 2>/dev/null || true)
  [ "$pid" = "$PPID" ] || die "remote reply lifecycle lock is not held by the caller"
}

case "${1:-}" in
  arm) shift; [ "$#" -eq 1 ] || usage; cmd_arm "$@" ;;
  arm-locked) shift; [ "$#" -eq 1 ] || usage; require_parent_lifecycle_lock "$1"; cmd_arm_locked "$@" ;;
  source) shift; [ "$#" -eq 1 ] || usage; cmd_source "$@" ;;
  handle) shift; [ "$#" -eq 3 ] || usage; cmd_handle "$@" ;;
  autohandle) shift; [ "$#" -eq 3 ] || usage; cmd_autohandle "$@" ;;
  ingest) shift; [ "$#" -eq 2 ] || usage; cmd_ingest "$@" ;;
  classify) shift; [ "$#" -eq 1 ] || usage; classify_result "$1" ;;
  terminal) shift; [ "$#" -eq 1 ] || usage; [ -s "$1" ] ;;
  self-announcing) shift; [ "$#" -eq 0 ] || usage; exit 0 ;;
  source-id) shift; [ "$#" -eq 1 ] || usage; source_id "$1" ;;
  retire) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; cmd_retire "$@" ;;
  retire-quiesce-locked) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; require_parent_lifecycle_lock "$1"; cmd_retire_quiesce_locked "$@" ;;
  retire-finalize-locked) shift; [ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage; require_parent_lifecycle_lock "$1"; cmd_retire_finalize_locked "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
