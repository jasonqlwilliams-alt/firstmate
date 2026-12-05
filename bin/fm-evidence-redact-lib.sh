# shellcheck shell=bash
# Shared redaction for terminal captures that Firstmate writes as evidence.
# Usage: . bin/fm-evidence-redact-lib.sh; <capture> | fm_evidence_redact
#
# ONE OWNER for what an evidence capture may not carry. A live guard's pane
# dump, a lab transcript, or a test artifact written for evidence is routinely
# collected by an outside validation tool and can end up public, so every such
# writer pipes its bytes through fm_evidence_redact before writing them.
# Output that only feeds a check (a classifier read, a grep for a marker) is
# not evidence and stays raw.
#
# Replaced, case-insensitively and longest value first:
#   <home>  the real home directory from the account database, the current
#           $HOME, and the physical (symlink-resolved) form of each
#   <host>  the node name and its short form, plus $HOSTNAME
#   <user>  the account name, plus $USER and $LOGNAME
# A home path is replaced wherever it appears.
# A user or host name is replaced only as a whole word, never inside a longer
# alphanumeric run, so a short name does not shred ordinary words; capture
# evidence without terminal styling (tmux capture-pane without -e), because an
# escape sequence's final letter glued to a name hides that word boundary.
# Empty values and a home of "/" are never patterns.
# Each line is read once, so a placeholder is never redacted a second time.
# The filter always ends its output with a newline.

# fm_evidence_redact_table: print "<placeholder>\t<value>" pattern rows,
# longest value first, one row per distinct case-insensitive value.
fm_evidence_redact_table() {
  local user host home real_home candidate phys
  local -a rows=()
  user=$(id -un 2>/dev/null) || user=
  host=$(uname -n 2>/dev/null) || host=
  for candidate in "$user" "${USER:-}" "${LOGNAME:-}"; do
    [ -n "$candidate" ] && rows+=("<user>"$'\t'"$candidate")
  done
  for candidate in "$host" "${host%%.*}" "${HOSTNAME:-}" "${HOSTNAME%%.*}"; do
    [ -n "$candidate" ] && rows+=("<host>"$'\t'"$candidate")
  done
  real_home=
  case "$user" in
    '' | *[!A-Za-z0-9._-]*) ;;
    *) eval "real_home=~$user" ;;
  esac
  for home in "$real_home" "${HOME:-}"; do
    home=${home%/}
    case "$home" in '' | '~'*) continue ;; esac
    rows+=("<home>"$'\t'"$home")
    phys=$(cd -P -- "$home" 2>/dev/null && pwd -P) || phys=
    phys=${phys%/}
    [ -n "$phys" ] && rows+=("<home>"$'\t'"$phys")
  done
  [ "${#rows[@]}" -gt 0 ] || return 0
  printf '%s\n' "${rows[@]}" | LC_ALL=C awk -F '\t' '
    { key = tolower($2); if (!(key in seen)) { seen[key] = 1; printf "%d\t%s\n", length($2), $0 } }
  ' | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr | cut -f2-
}

# fm_evidence_redact: stdin -> stdout, with every pattern from
# fm_evidence_redact_table replaced by its placeholder.
fm_evidence_redact() {
  FM_EVIDENCE_REDACT_TABLE=$(fm_evidence_redact_table) LC_ALL=C awk '
    BEGIN {
      n = split(ENVIRON["FM_EVIDENCE_REDACT_TABLE"], rows, "\n")
      count = 0
      for (r = 1; r <= n; r++) {
        tab = index(rows[r], "\t")
        if (tab == 0) continue
        count++
        ph[count] = substr(rows[r], 1, tab - 1)
        pattern[count] = identifier_pattern(tolower(substr(rows[r], tab + 1)))
        word[count] = (ph[count] != "<home>")
      }
    }
    function identifier_pattern(value,    slash, raw, json, c, literal, i) {
      slash = "\\\\"
      for (i = 1; i <= length(value); i++) {
        c = substr(value, i, 1)
        literal = index("\\.^$[]()|*+?{}", c) ? "\\" c : c
        raw = raw literal
        if (c == "/") json = json slash "?/"
        else if (c == "\\" || c == "\"") json = json slash literal
        else json = json literal
      }
      return raw == json ? raw : "(" raw "|" json ")"
    }
    function alnum(c) { return c ~ /^[A-Za-z0-9]$/ }
    {
      line = $0
      low = tolower(line)
      out = ""
      pos = 1
      total = length(line)
      while (pos <= total) {
        rest = substr(low, pos)
        first = 0
        for (k = 1; k <= count; k++) {
          if (match(rest, pattern[k]) && (first == 0 || RSTART < first)) first = RSTART
        }
        if (first == 0) { out = out substr(line, pos); break }
        hit = pos + first - 1
        out = out substr(line, pos, first - 1)
        rest = substr(low, hit)
        done = 0
        for (k = 1; k <= count; k++) {
          if (!match(rest, "^" pattern[k])) continue
          if (word[k] && hit > 1 && alnum(substr(line, hit - 1, 1))) continue
          if (word[k] && alnum(substr(line, hit + RLENGTH, 1))) continue
          out = out ph[k]
          pos = hit + RLENGTH
          done = 1
          break
        }
        if (!done) { out = out substr(line, hit, 1); pos = hit + 1 }
      }
      print out
    }
  '
}
