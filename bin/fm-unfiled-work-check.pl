use strict;
use warnings;

use Cwd qw(realpath);
use Encode qw(decode encode FB_CROAK LEAVE_SRC);
use Errno qw(ENOENT);
use Fcntl qw(O_APPEND O_CREAT O_NOFOLLOW O_NONBLOCK O_RDONLY O_RDWR);
use File::Basename qw(basename);
use File::Temp qw(tempfile);
use FindBin qw($Bin);
use JSON::PP ();
use POSIX qw(strftime);

my ($root, $state, $now, $backend, $backlog_bound, $registry) = @ARGV;
my ($home, $data) = @ENV{qw(FM_HOME FM_DATA_OVERRIDE)};
my $log = "$state/turn-gap.log";
my $ledger = "$state/.unfiled-work-seen";
my $default_archive = "$data/done-archive.md";
my $grace = 30 * 60;
my $json = JSON::PP->new->ascii->canonical->allow_nonref;
my $task_id = qr/[A-Za-z0-9][A-Za-z0-9._-]*/;
my %system_entry = map { $_ => 1 } qw(
  backlog.md done-archive.md note-archive.md captain.md captain-shared.md
  learnings.md memory-archive.md charter.md projects.md secondmates.md system-state.md
  extensions handoff remote-secondmates session-handoffs
);

sub utf8_text {
    return decode('UTF-8', $_[0], FB_CROAK | LEAVE_SRC);
}

sub read_text {
    my ($path, $optional) = @_;
    if (!sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)) {
        return '' if $optional && $! == ENOENT;
        die "Cannot open record\n";
    } else {
        die "Record is not a regular file\n" unless -f $file;
        my $text = '';
        while (1) {
            my $length = sysread($file, my $chunk, 65536);
            die "Cannot read record\n" unless defined $length;
            last unless $length;
            $text .= $chunk;
        }
        utf8_text($text);
        return $text;
    }
}

sub normalized_path {
    my ($path) = @_;
    my @parts;
    for my $part (split m{/+}, $path) {
        next if $part eq '' || $part eq '.';
        if ($part eq '..' && @parts && $parts[-1] ne '..') {
            pop @parts;
        } elsif ($part ne '..' || $path !~ m{\A/}) {
            push @parts, $part;
        }
    }
    return ($path =~ m{\A/} ? '/' : '') . join('/', @parts);
}

sub archive_setting {
    my ($path) = @_;
    my $in_markdown = 0;
    for my $line (split /\n/, read_text($path, 1)) {
        if ($line =~ /\A\s*\[/) {
            $in_markdown = $line =~ /\A\s*\[markdown\]\s*(?:#.*)?\z/;
        } elsif ($in_markdown && $line =~ /\A\s*archive\s*=\s*(.*)\z/) {
            my $value = $1;
            die "Invalid archive setting\n" unless $value =~ /\A(?:"([^"]*)"|'([^']*)')\s*(?:#.*)?\z/;
            my $archive = defined($1) ? $1 : $2;
            die "Invalid archive path\n" if $archive =~ /[\x00-\x1f\x7f]/;
            return $archive;
        }
    }
    return '';
}

sub effective_archive {
    my $archive = archive_setting("$root/.tasks.toml");
    if ($archive eq '' && length($ENV{HOME} // '')) {
        $archive = archive_setting("$ENV{HOME}/.tasks-axi/config.toml");
    }
    return $default_archive if $archive eq '';
    $archive = normalized_path($archive =~ m{\A/} ? $archive : "$root/$archive");
    die "Archive is outside the home\n" unless index($archive, "$home/") == 0;
    if (-e $archive || -l $archive) {
        die "Archive resolves to another path\n" unless (realpath($archive) // '') eq $archive;
    }
    return $archive;
}

sub markdown_rows {
    my ($text, $archive) = @_;
    my (@rows, $section, $in_row);
    for my $line (split /\r?\n/, $text) {
        if ($line =~ /\A##[ \t]+(.*?)[ \t]*\z/) {
            $section = lc($1);
            $section = 'done' if $section =~ /\Adone(?:\s|\z)/
                || ($archive && $section =~ /\Aarchived \d{4}-\d{2}-\d{2}\z/);
            $in_row = 0;
            next;
        }
        my ($id, $title);
        if (($section // '') eq 'in flight' && $line =~ /\A- \*\*($task_id)\*\* - (.*)\z/) {
            ($id, $title) = ($1, $2);
        } elsif ($line =~ /\A- \[([ x])\] ($task_id) - (.*)\z/) {
            my ($check, $key, $text) = ($1, $2, $3);
            if (defined($section) && ($check eq 'x' ? $section eq 'done'
                    : $section eq 'queued' || $section eq 'in flight')) {
                ($id, $title) = ($key, $text);
            }
        }
        if (defined $id) {
            push @rows, [$id, $title];
            $in_row = 1;
        } elsif ($in_row && $line =~ /\A  (.*)\z/) {
            $rows[-1][1] .= "\n$1";
        } elsif ($line =~ /\S/) {
            $in_row = 0;
        }
    }
    return @rows;
}

sub toon_text {
    my ($cell) = @_;
    return $cell unless $cell =~ /\A"/;
    my $value = $json->decode(utf8_text($cell));
    die "Invalid backlog field\n" if !defined($value) || ref($value);
    return encode('UTF-8', $value);
}

sub adapter_rows {
    my (@entries) = @_;
    my $child;
    local $SIG{ALRM} = sub {
        kill 'KILL', $child if $child;
        die "Backlog query timed out\n";
    };
    my $query = sub {
        $child = open(my $pipe, '-|', 'bash', "$Bin/fm-tasks-axi.sh", @_)
            or die "Cannot start backlog query\n";
        my @lines = <$pipe>;
        my $ok = close($pipe);
        undef $child;
        die "Backlog query failed\n" unless $ok;
        s/\r?\n\z// for @lines;
        return @lines;
    };
    my @rows;
    alarm 10;
    my $ok = eval {
        my @lines = $query->('list', '--limit', '1000000', '--fields', 'body,links');
        my ($count) = (shift(@lines) // '') =~ /\Acount: (\d+)\z/;
        die "Incomplete backlog listing\n" unless defined $count;
        if ($count) {
            die "Missing backlog table\n" unless (shift(@lines) // '')
                eq "tasks[$count]{id,state,kind,repo,title,body,links}:";
            my $cell = qr/("(?:[^"\\]|\\.)*"|[^,"]*)/;
            my $row = join(',', ($cell) x 7);
            for (1 .. $count) {
                my @fields = (shift(@lines) // '') =~ /\A  $row\z/;
                die "Invalid backlog row\n" unless @fields;
                my ($id, $title, $body, $links) = map { toon_text($_) } @fields[0, 4, 5, 6];
                die "Invalid backlog ID\n" unless $id =~ /\A$task_id\z/;
                push @rows, [$id, $title, $body, $links];
            }
            my %ids = map { $_->[0] => 1 } @rows;
            if (grep { !$ids{$_->[1]} } @entries) {
                for my $row (@rows) {
                    my ($id, $title, $body) = @$row;
                    my $truncated = qr/\n\.\.\. \(truncated, \d+ chars total - use show \Q$id\E --full to see complete text\)\z/;
                    next unless $title =~ $truncated || $body =~ $truncated;
                    my @detail = $query->('show', $id, '--full');
                    my %fields = map { /\A  (id|title|body|links): (.+)\z/ } @detail;
                    die "Incomplete backlog detail\n" unless (shift(@detail) // '') eq 'task:'
                        && exists($fields{id}) && toon_text($fields{id}) eq $id
                        && exists($fields{title}) && exists($fields{body}) && exists($fields{links});
                    @$row[1 .. 3] = map { toon_text($fields{$_}) } qw(title body links);
                }
            }
        }
        1;
    };
    alarm 0;
    die "Incomplete adapter evidence\n" unless $ok;
    return @rows;
}

sub eligible_entries {
    my ($archive) = @_;
    my %secondmate = map { $_ => 1 } split /\n/, $registry;
    opendir(my $dir, $data) or die "Cannot scan data directory\n";
    my @entries;
    for my $name (sort readdir($dir)) {
        next if $name =~ /\A\./ || $system_entry{$name}
            || $name =~ /\Astatus-report-\d{4}-\d{2}-\d{2}\.md\z/;
        my $path = "$data/$name";
        next if (defined($archive) && $path eq $archive) || -l $path;
        my $directory = -d $path;
        next unless $directory || ($name =~ /\.md\z/ && -f $path);
        my $id = $directory ? $name : substr($name, 0, -3);
        next if $secondmate{$id};
        my @kinds = read_text("$state/$id.meta", 1) =~ /^kind=(.*)$/mg;
        next if @kinds && $kinds[-1] eq 'secondmate';
        if ($directory && -f "$path/brief.md" && !-l "$path/brief.md") {
            open(my $brief, '<', "$path/brief.md") or die "Cannot read brief\n";
            next if (<$brief> // '') =~ /\AYou are a persistent second mate managed by the main firstmate\./;
        }
        push @entries, [$path, $id, $directory];
    }
    return @entries;
}

sub reference_paths {
    my ($text) = @_;
    my $prefix = join('|', map { quotemeta($_) } ('data', substr($data, length($home) + 1), basename($data), $data));
    my $start = qr{(?:\./)?(?:$prefix)/};
    my (%references, %parents);
    while ($text =~ m{
          \]\([ \t]*(?:<(?<link_angle>[^<>\r\n]+)>|(?<link>[^\s()<>\r\n]+))(?=[ \t)]|\z)
        | (?<!\x60)(?<ticks>\x60+)(?<code>$start[^\r\n]*?)\k<ticks>(?!\x60)
        | <(?<angle>$start[^<>\r\n]+)>
        | "(?<double>$start[^"\r\n]+)"
        | '(?<single>$start[^'\r\n]+)'
        | (?<bare>(?<![\w/%.-])$start[^\s\x60<>()\[\]"',;!?]+)
    }gx) {
        my $path = $+{link} // $+{link_angle};
        if (defined $path) {
            next if $path =~ m{\A(?:[A-Za-z][A-Za-z0-9+.-]*:|//)};
            $path =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
        } else {
            $path = $+{code} // $+{angle} // $+{double} // $+{single} // $+{bare};
            $path =~ s/\.+\z// if defined $+{bare};
        }
        $path = normalized_path($path);
        $references{$path} = 1;
        $parents{$path} = 1 while $path =~ s{/[^/]+\z}{};
    }
    return (\%references, \%parents);
}

sub write_log {
    my ($message, $prefix) = @_;
    sysopen(my $file, $log, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0600)
        or return 0;
    my @info = stat($file);
    return 0 unless @info && -f _ && $info[3] == 1 && chmod(0600, $file) == 1;
    if (defined $prefix) {
        seek($file, 0, 0) or return 0;
        while (my $line = <$file>) {
            return 1 if $line =~ /\A\[[^\]]+\] \Q$prefix\E\d+s\n\z/;
        }
    }
    my $stamp = strftime('%Y-%m-%dT%H:%M:%S%z', localtime($now));
    my $record = "[$stamp] $message\n";
    return (syswrite($file, $record) // 0) == length($record);
}

sub run {
    my $archive;
    if ($backend eq '' || ($backend eq 'markdown' && !eval { $archive = effective_archive(); 1 })) {
        write_log('unfiled-work check skipped: cannot resolve the Markdown archive');
        return;
    }
    my @entries = eligible_entries($archive);
    my $previous = read_text($ledger, 1);
    my $old = length($previous) ? $json->decode(utf8_text($previous)) : {};
    my (%new, @rows);
    my $complete = $backlog_bound && @entries && eval {
        if ($backend eq 'markdown') {
            push @rows, markdown_rows(read_text("$data/backlog.md", 0), 0);
            push @rows, markdown_rows(read_text($default_archive, 1), 1);
            push @rows, markdown_rows(read_text($archive, 1), 1) if $archive ne $default_archive;
        } else {
            @rows = adapter_rows(@entries);
        }
        1;
    };
    my %ids = map { $_->[0] => 1 } @rows;
    my ($references, $parents) = reference_paths(join("\n", map { @$_[1 .. $#$_] } @rows));
    for my $entry (@entries) {
        my ($path, $id, $directory) = @$entry;
        my $key = substr($path, length($home) + 1);
        my $name = utf8_text($key);
        if (!$complete) {
            $new{$name} = $old->{$name} if exists $old->{$name};
            next;
        }
        my @aliases = ($path, $key, 'data/' . basename($path), basename($data) . '/' . basename($path));
        next if $ids{$id} || grep { $references->{$_} || ($directory && $parents->{$_}) } @aliases;
        my ($first_seen, $logged) = @{$old->{$name} // [$now, JSON::PP::false]};
        if (!$logged && $now - $first_seen >= $grace) {
            my $prefix = 'unfiled-work: path=' . $json->encode($name) . " first_seen=$first_seen age=";
            $logged = write_log($prefix . ($now - $first_seen) . 's', $prefix) ? JSON::PP::true : JSON::PP::false;
        }
        $new{$name} = [$first_seen, $logged];
    }
    my $updated = $json->encode(\%new);
    return if $updated eq $json->encode($old);
    if (!%new) {
        unlink($ledger);
        return;
    }
    my ($temp, $path) = tempfile('.unfiled-work-seen.XXXXXX', DIR => $state, UNLINK => 1);
    print {$temp} $updated or die "Cannot write observation record\n";
    close($temp) && rename($path, $ledger) or die "Cannot publish observation record\n";
}

eval { run(); };
