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
# Herdr and other captures without soft-wrap information can leave wrapped identifiers visible.
# The runner streams test output as emitted, including unfiltered output from tests with TMPDIR inside the home directory.
# Repository-relative paths are shown as-is.
# The filter always ends its output with a newline.

# fm_evidence_redact_table: print "<placeholder>\t<value>" pattern rows,
# longest value first, one row per distinct case-insensitive value.
fm_evidence_redact_table() (
  set -o pipefail
  local user host env_host home real_home candidate phys
  local -a rows=()
  user=$(id -un 2>/dev/null) || return 1
  [ -n "$user" ] || return 1
  if command -v getent >/dev/null 2>&1; then
    real_home=$(getent passwd "$user" 2>/dev/null | cut -s -d : -f 6) || return 1
  elif command -v dscl >/dev/null 2>&1; then
    real_home=$(dscl /Search -read "/Users/$user" NFSHomeDirectory 2>/dev/null \
      | sed -n 's/^NFSHomeDirectory: //p') || return 1
  else
    case "$user" in *[!A-Za-z0-9._-]*) return 1 ;; esac
    real_home=$(bash -c "printf '%s\\n' ~$user" 2>/dev/null) || return 1
  fi
  case "$real_home" in /*) ;; *) return 1 ;; esac
  host=$(uname -n 2>/dev/null) || return 1
  env_host=${HOSTNAME:-}
  for candidate in "$user" "${USER:-}" "${LOGNAME:-}"; do
    [ -n "$candidate" ] && rows+=("<user>"$'\t'"$candidate")
  done
  for candidate in "$host" "${host%%.*}" "$env_host" "${env_host%%.*}"; do
    [ -n "$candidate" ] && rows+=("<host>"$'\t'"$candidate")
  done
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
)

# fm_evidence_redact: stdin -> stdout, with every pattern from
# fm_evidence_redact_table replaced by its placeholder.
fm_evidence_redact() {
  local table
  table=$(fm_evidence_redact_table) || return 1
  FM_EVIDENCE_REDACT_TABLE=$table LC_ALL=C awk '
    BEGIN {
      n = split(ENVIRON["FM_EVIDENCE_REDACT_TABLE"], rows, "\n")
      count = 0
      for (r = 1; r <= n; r++) {
        tab = index(rows[r], "\t")
        if (tab == 0 || tab == length(rows[r])) continue
        count++
        ph[count] = substr(rows[r], 1, tab - 1)
        val[count] = tolower(substr(rows[r], tab + 1))
        len[count] = length(val[count])
        word[count] = (ph[count] != "<home>")
        if (!word[count]) have_home = 1
      }
      if (!have_home) exit 1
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
          at = index(rest, val[k])
          if (at > 0 && (first == 0 || at < first)) first = at
        }
        if (first == 0) { out = out substr(line, pos); break }
        hit = pos + first - 1
        out = out substr(line, pos, first - 1)
        done = 0
        for (k = 1; k <= count; k++) {
          if (substr(low, hit, len[k]) != val[k]) continue
          if (word[k] && hit > 1 && alnum(substr(line, hit - 1, 1))) continue
          if (word[k] && alnum(substr(line, hit + len[k], 1))) continue
          out = out ph[k]
          pos = hit + len[k]
          done = 1
          break
        }
        if (!done) { out = out substr(line, hit, 1); pos = hit + 1 }
      }
      print out
    }
  '
}
