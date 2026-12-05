#!/usr/bin/env bash

fm_status_append_record() {  # <status-file> <line> [once]
  local rc=0
  perl -MFcntl=:DEFAULT,:seek,:flock -e '
    my ($file, $line, $mode) = @ARGV;
    sysopen(my $status, $file, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK)
      or die "cannot open status log $file: $!\n";
    -f $status or die "status log is not a regular file: $file\n";
    flock($status, LOCK_EX) or die "cannot lock status log $file: $!\n";

    my $end = sysseek($status, 0, SEEK_END);
    defined($end) or exit 2;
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
    if ($offset != $end) {
      my @current = stat($status);
      @current && $current[7] == $end && truncate($status, $offset) or exit 2;
    }

    my $record = "$line\n";
    if ($mode eq "once" && $offset > 0) {
      seek($status, 0, SEEK_SET) or exit 2;
      local $! = 0;
      while (my $existing = <$status>) {
        exit 1 if $existing eq $record;
      }
      exit 2 if $!;
    }
    my $written = syswrite($status, $record);
    defined($written) && $written == length($record) && close($status) or exit 2;
  ' -- "$1" "$2" "${3-}" || rc=$?
  case "$rc" in
    0|1) return "$rc" ;;
    *) return 2 ;;
  esac
}
