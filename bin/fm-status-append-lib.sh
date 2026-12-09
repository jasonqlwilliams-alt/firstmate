#!/usr/bin/env bash

fm_status_read_stdin() {  # <result-var>
  local stdin_record
  if IFS= read -r -d '' stdin_record || [[ "${stdin_record%$'\n'}" == *$'\n'* ]]; then
    printf '%s\n' "error: status input requires one line without NUL or embedded newlines" >&2
    return 1
  fi
  printf -v "$1" '%s' "${stdin_record%$'\n'}"
}

fm_status_append_record() {  # <status-file> <line> [once|replay [occurrence-path-prefix source-line]]
  local rc=0
  {
    if [ -n "${4-}" ]; then
      printf '%s\n' "$5"
    fi
    printf '%s\n' "$2"
  } | perl -MFcntl=:DEFAULT,:seek,:flock -e '
    my ($file, $mode, $occurrence_prefix) = @ARGV;
    binmode(STDIN, ":raw") or exit 2;
    my $occurrence;
    if ($occurrence_prefix ne "") {
      require Digest::SHA;
      require File::Temp;
      my $source_line = <STDIN>;
      defined($source_line) && $source_line =~ /\n\z/ or exit 2;
      $occurrence = $occurrence_prefix . "." . Digest::SHA::sha256_hex($source_line);
    }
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

    if (defined($occurrence)) {
      if (-e $occurrence || -l $occurrence) {
        sysopen(my $index, $occurrence, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 2;
        -f $index or exit 2;
        my $entry = <$index>;
        defined($entry) && $entry =~ /\A([0-9]+) ([0-9]+) ([0-9a-f]{64})\n\z/ or exit 2;
        my ($position, $length, $hash) = ($1, $2, $3);
        if ($position + $length <= $end) {
          defined(sysseek($status, $position, SEEK_SET)) or exit 2;
          my $read = sysread($status, my $previous, $length);
          defined($read) && $read == $length or exit 2;
          exit 1 if Digest::SHA::sha256_hex($previous) eq $hash;
        }
      }
      my ($index, $temporary) = File::Temp::tempfile("$occurrence.XXXXXX");
      unless (printf($index "%d %d %s\n", $end, length($record), Digest::SHA::sha256_hex($record))
          && close($index) && rename($temporary, $occurrence)) {
        unlink($temporary);
        exit 2;
      }
    } elsif ($mode ne "" && $end > 0) {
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
  ' -- "$1" "${3-}" "${4-}" || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) return 2 ;;
  esac
}
