#!/usr/bin/env bash

fm_status_read_stdin() {  # <result-var>
  local stdin_record
  if IFS= read -r -d '' stdin_record || [[ "${stdin_record%$'\n'}" == *$'\n'* ]]; then
    printf '%s\n' "error: status input requires one line without NUL or embedded newlines" >&2
    return 1
  fi
  printf -v "$1" '%s' "${stdin_record%$'\n'}"
}

fm_status_append_record() {  # <status-file> <line> [once|replay]
  local rc=0
  printf '%s\n' "$2" | perl -MFcntl=:DEFAULT,:seek,:flock -e '
    my ($file, $mode) = @ARGV;
    binmode(STDIN, ":raw") or exit 2;
    my $record = do { local $/; <STDIN> };
    defined($record) && $record =~ /\n\z/ or exit 2;
    sysopen(my $status, $file, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK)
      or die "cannot open status log $file: $!\n";
    -f $status or die "status log is not a regular file: $file\n";
    flock($status, LOCK_EX) or die "cannot lock status log $file: $!\n";

    my $end = sysseek($status, 0, SEEK_END);
    defined($end) or exit 2;
    my $separator = "";
    if ($end > 0) {
      defined(sysseek($status, -1, SEEK_END)) or exit 2;
      my $read = sysread($status, my $last_byte, 1);
      defined($read) && $read == 1 or exit 2;
      $separator = "\n" if $last_byte ne "\n";
    }

    if ($mode eq "replay" && $separator ne "") {
      my $offset = $end;
      while ($offset > 0) {
        my $length = $offset > 4096 ? 4096 : $offset;
        $offset -= $length;
        defined(sysseek($status, $offset, SEEK_SET)) or exit 2;
        my $read = sysread($status, my $bytes, $length);
        defined($read) && $read == $length or exit 2;
        my $newline = rindex($bytes, "\n");
        next if $newline < 0;
        $offset += $newline + 1;
        last;
      }
      my @current = stat($status);
      @current && $current[7] == $end && truncate($status, $offset) or exit 2;
      $end = $offset;
      $separator = "";
    }

    if ($mode ne "" && $end > 0) {
      seek($status, 0, SEEK_SET) or exit 2;
      local $! = 0;
      while (my $existing = <$status>) {
        exit 1 if $existing eq $record;
      }
      exit 2 if $!;
    }
    my $append = $separator . $record;
    my $written = syswrite($status, $append);
    defined($written) && $written == length($append) && close($status) or exit 2;
  ' -- "$1" "${3-}" || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) return 2 ;;
  esac
}
