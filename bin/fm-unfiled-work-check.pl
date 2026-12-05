use strict;
use warnings;

use Encode qw(decode FB_CROAK LEAVE_SRC);
use Errno qw(EEXIST ENOENT);
use Fcntl qw(O_APPEND O_CREAT O_NOFOLLOW O_NONBLOCK O_RDONLY O_RDWR SEEK_END);
use File::Basename qw(basename dirname);
use File::Temp qw(tempfile);
use FindBin qw($Bin);
use JSON::PP ();
use POSIX qw(strftime tzset);

my ($mode, $state, $now, @owner) = @ARGV;
my ($root, $backend, $backlog_bound);
($root, $backend, $backlog_bound) = splice(@owner, 0, 3) if $mode eq 'scan';
my ($home, $data) = @ENV{qw(FM_HOME FM_DATA_OVERRIDE)};
my $log = "$state/turn-gap.log";
my $ledger = "$state/.unfiled-work-seen";
my $default_archive = $mode eq 'scan' ? "$data/done-archive.md" : undef;
my $grace = 30 * 60;
my $json = JSON::PP->new->ascii->canonical->allow_nonref;
my $task_id = qr/[A-Za-z0-9_-][A-Za-z0-9._-]*/;
my %system_entry = map { $_ => 1 } qw(
  backlog.md done-archive.md note-archive.md captain.md captain-shared.md
  learnings.md memory-archive.md charter.md projects.md secondmates.md system-state.md
  extensions handoff remote-secondmates session-handoffs
);

sub utf8_text {
    return decode('UTF-8', $_[0], FB_CROAK | LEAVE_SRC);
}

sub read_text {
    my ($path, $optional, $follow) = @_;
    my $flags = O_RDONLY | O_NONBLOCK | ($follow ? 0 : O_NOFOLLOW);
    if (!sysopen(my $file, $path, $flags)) {
        return '' if $optional && $! == ENOENT && !-l $path;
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

sub home_local_path {
    my ($path) = @_;
    return unless index($path, "$home/") == 0;
    my $resolved = $home;
    for my $part (split m{/+}, substr($path, length($home) + 1)) {
        next if $part eq '';
        return if -e $resolved && !-d $resolved;
        if ($part eq '..') {
            return if $resolved eq $home || !-d $resolved;
            $resolved = dirname($resolved);
        } elsif ($part ne '.') {
            $resolved .= "/$part";
            return if -l $resolved;
        }
    }
    return $resolved;
}

sub archive_setting {
    my ($path, $follow) = @_;
    my $in_markdown = 0;
    my $archive;
    for my $line (split /\n/, read_text($path, 1, $follow)) {
        if ($line =~ /\A\s*\[/) {
            $in_markdown = $line =~ /\A\s*\[\s*markdown\s*\]\s*(?:#.*)?\z/;
        } elsif ($in_markdown && $line =~ /\A\s*archive\s*=\s*(.*)\z/) {
            my $value = $1;
            die "Invalid archive setting\n" unless $value =~ /\A(?:"([^"]*)"|'([^']*)')\s*(?:#.*)?\z/;
            $archive = defined($1) ? $1 : $2;
        }
    }
    return $archive;
}

sub effective_archive {
    my $archive = archive_setting("$root/.tasks.toml");
    if (!defined($archive) && length($ENV{HOME} // '')) {
        $archive = archive_setting("$ENV{HOME}/.tasks-axi/config.toml", 1);
    }
    return $default_archive unless defined($archive);
    die "Invalid archive path\n" if utf8_text($archive) !~ /\S/ || $archive =~ /[\x00-\x1f\x7f]/;
    return home_local_path($archive =~ m{\A/} ? $archive : "$root/$archive")
        // die "Cannot resolve a home-local archive\n";
}

sub markdown_rows {
    my ($text, $archive) = @_;
    my (@rows, $in_row);
    my $section = '';
    my $date = qr/\d{4}-\d{2}-\d{2}/;
    my $dependency = qr/blocked-by:[ \t]+$task_id/;
    my $metadata = qr/
          (?:repo|kind|hold):\ [^()]+
        | priority:\ [0-4]
        | hold-kind:\ (?:captain|external|load|parked|future)
        | hold-until:\ $date
        | (?:since|done)\ $date
    /x;
    for my $line (split /\r?\n/, $text) {
        if ($line =~ /\A##[ \t]+(.*?)[ \t]*\z/) {
            $section = lc($1);
            $section = 'done' if $section =~ /\Adone(?:[ \t]*\(\d{4}\))?\z/;
            $section = 'archived' if $archive && $section =~ /\Aarchived $date\z/;
            $in_row = 0;
            next;
        }
        my ($id, $title);
        if (($section eq 'in flight' || $section eq 'archived')
                && $line =~ /\A[-*][ \t]+\*\*($task_id)\*\*[ \t]+-[ \t]+(.*)\z/) {
            ($id, $title) = ($1, $2);
        } elsif ($line =~ /\A[-*][ \t]+\[([ xX])\][ \t]+($task_id)[ \t]+-[ \t]+(.*)\z/) {
            my ($check, $key, $text) = ($1, $2, $3);
            if ($section eq 'archived' || ($check ne ' ' ? $section eq 'done'
                    : $section eq 'queued' || $section eq 'in flight')) {
                ($id, $title) = ($key, $text);
            }
        }
        if (defined $id) {
            $title =~ s/[ \t]+$dependency[ \t]+-[ \t]+.*\z//;
            $title =~ s/(?:[ \t]+(?:\($metadata\)|$dependency))+[ \t]*\z//;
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

sub eligible_entries {
    my ($archive) = @_;
    my %secondmate = map { chomp; $_ => 1 } <STDIN>;
    opendir(my $state_dir, $state) or die "Cannot scan state directory\n";
    my %metadata = map { $_ => 1 } grep { /\.meta\z/ } readdir($state_dir);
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
        my $companion = "$id.meta";
        if ($metadata{$companion}) {
            my @kinds = read_text("$state/$companion", 1) =~ /^kind=(.*)$/mg;
            next if @kinds && $kinds[-1] eq 'secondmate';
        }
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
    my $prefix = join('|', map { quotemeta($_) } (basename($data), $data));
    my $start = qr{(?:\./)?(?:$prefix)/};
    my $escape = qr/\\([[:punct:]])/a;
    my $backslash = qr/(?>$escape|\\)/;
    my (%references, %parents);
    while ($text =~ m{
        (?(DEFINE)
            (?<balanced>\((?:[^\s()<>\\]++|$backslash|(?&balanced))*\))
            (?<label>\[(?:[^\[\]\\]++|$backslash|(?&label))*\])
        )
          (?&label)\([ \t]*(?:<(?<link_angle>(?:[^<>\\\r\n]++|$backslash)*)>
                            | (?<link>(?:[^\s()<>\\]++|$backslash|(?&balanced))*))
          (?:[ \t]+(?:"(?:[^"\\\r\n]++|$backslash)*"|'(?:[^'\\\r\n]++|$backslash)*'
                    | \((?:[^()\\\r\n]++|$backslash)*\)))?[ \t]*\)
        | (?<!\x60)(?<ticks>\x60+)(?<code>$start[^\r\n]*?)\k<ticks>(?!\x60)
        | <(?<angle>$start[^<>\r\n]+)>
        | "(?<double>$start[^"\r\n]+)"
        | '(?<single>$start[^'\r\n]+)'
        | (?<external>(?<![\w.+-])(?:[A-Za-z][A-Za-z0-9+.-]*:)?//[^\s\x60<>"']+)
        | (?<![\w/%.-])(?:(?<![\\*])(?<emphasis>\*{1,3}|_{1,3}))?
          (?<bare>$start(?:
                (?(<emphasis>)
                    (?:(?!\k<emphasis>(?![\w*_]))[^\s\x60<>()"\\])++
                  | [^\s\x60<>()"\\]++
                )
              | $backslash | (?&balanced)
          )++)
          (?(<emphasis>)\k<emphasis>(?![\w*_]))
    }gx) {
        next if defined $+{external};
        my $bare = defined $+{bare};
        my $path = $+{link} // $+{link_angle};
        if (defined $path) {
            $path =~ s/$escape/$1/g;
            next if $path =~ m{\A(?:[A-Za-z][A-Za-z0-9+.-]*:|//)};
            $path =~ s/[?#].*\z//;
            $path =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
        } else {
            $path = $+{code} // $+{angle} // $+{double} // $+{single} // $+{bare};
        }
        my $resolved;
        while (1) {
            my $candidate = $path;
            $candidate =~ s/$escape/$1/g if $bare;
            $candidate =~ s{\A\./}{};
            $candidate = "$root/$candidate" unless $candidate =~ m{\A/};
            $resolved = home_local_path($candidate);
            last unless $bare && defined($resolved) && !-e $resolved
                && $path =~ s/(?<!\\)(?:\\\\)*\K[.,;:!?\]']\z//;
        }
        next unless defined($resolved) && index($resolved, "$data/") == 0;
        $references{$resolved} = 1;
        $parents{$resolved} = 1 while $resolved =~ s{/[^/]+\z}{};
    }
    return (\%references, \%parents);
}

sub submit_results {
    my ($result) = @_;
    local $SIG{PIPE} = 'IGNORE';
    open(my $publisher, '|-', 'bash', "$Bin/fm-unfiled-work-check.sh", '--publish', $state, $now, @owner)
        or return;
    print {$publisher} $json->encode($result);
    close($publisher);
}

sub open_private_log {
    sysopen(my $file, $log, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0600)
        or return;
    my @info = stat($file);
    return unless @info && -f _ && $info[3] == 1 && ($info[2] & 0077) == 0;
    return $file;
}

sub committed_alerts {
    my ($file) = @_;
    seek($file, 0, 0) or return;
    my %committed;
    local $! = 0;
    while (my $line = <$file>) {
        if ($line =~ /\A\[[^\]]+\] (unfiled-work: path="(?:[^"\\]|\\.)*" first_seen=\d+ age=)\d+s\n\z/) {
            $committed{$1} = 1;
        }
    }
    return if $!;
    return \%committed;
}

sub write_log {
    my ($file, $message) = @_;
    my $stamp = strftime('%Y-%m-%dT%H:%M:%S%z', localtime($now));
    my $record = "[$stamp] $message\n";
    my $end = sysseek($file, 0, SEEK_END);
    return 0 unless defined $end;
    if ($end > 0) {
        return 0 unless defined sysseek($file, -1, SEEK_END);
        return 0 unless (sysread($file, my $last_byte, 1) // 0) == 1;
        $record = " [incomplete]\n$record" unless $last_byte eq "\n";
    }
    return (syswrite($file, $record) // 0) == length($record);
}

sub ascii_text {
    my ($text) = @_;
    $text =~ s/[^\x20-\x7e]/?/g;
    return $text;
}

# Drop one Packet Router note for Eleusis about a newly logged overdue entry.
# The hook resolves the inbox through bin/fm-packet-router-lib.sh; an empty
# value means no inbox is configured and nothing is written. Publication never
# overwrites an existing packet. Returns an error string, or nothing.
sub write_packet {
    my ($name, $age, $first_seen) = @_;
    my $inbox = $ENV{FM_UNFILED_PACKET_INBOX} // '';
    return unless $inbox =~ m{\A/};
    return 'inbox directory is missing' unless -d $inbox;
    my $label = ascii_text($ENV{FM_UNFILED_HOME_LABEL} // 'home');
    my $entry = ascii_text($name);
    $entry =~ s{\Adata/}{};
    my $slug = lc($entry);
    $slug =~ s/[^a-z0-9]+/-/g;
    $slug =~ s/\A-+|-+\z//g;
    $slug = substr($slug, 0, 40) || 'entry';
    my $packet_id = 'pkt-unfiled-work-' . strftime('%Y%m%dT%H%M%S', gmtime($now)) . "-$slug-$$-" . int(rand(1e6));
    my $created = do {
        local $ENV{TZ} = 'America/Los_Angeles';
        tzset();
        my $stamp = strftime('%Y-%m-%dT%H:%M:%S', localtime($now));
        $stamp;
    };
    tzset();
    my $first_seen_utc = strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($first_seen));
    my $dedupe = $json->encode("fm:unfiled-work:$label:$entry:$first_seen");
    my $packet = join("\n",
        '---',
        'type: continuum-packet',
        'schema: packet-router/v1',
        'kind: note',
        "id: $packet_id",
        'from: firstmate',
        'role_target: eleusis',
        'priority: normal',
        'created_at_pt: ' . $json->encode($created),
        'ttl_hours: 24',
        "dedupe_key: $dedupe",
        'status: new',
        'ask_of: eleusis',
        'read_only: true',
        '---',
        '',
        '# Intent',
        '',
        'Work absorbed into a FirstMate home data directory has no backlog row after 30 minutes.',
        '',
        '# Evidence',
        '',
        "- home: $label",
        "- entry: $entry",
        "- age_seconds: $age",
        "- first_seen_utc: $first_seen_utc",
        '',
        '# Ask',
        '',
        "- File $entry on the $label backlog, or record why it stays off.",
        '');
    my $dest = "$inbox/$packet_id.md";
    my ($temp, $temp_path) = eval { tempfile('.fm-unfiled-work.XXXXXX', DIR => $inbox, UNLINK => 0) };
    return 'could not create a temp file' unless $temp;
    my $written = (print {$temp} $packet) && close($temp);
    my $error;
    if (!$written) {
        $error = 'could not write the packet';
    } elsif (!link($temp_path, $dest)) {
        if ($! == EEXIST) {
            $error = 'packet name already exists';
        } elsif (system('cp', '-n', '--', $temp_path, $dest) != 0 || !-f $dest || -s $dest != length($packet)) {
            $error = 'could not move the packet into place';
        }
    }
    unlink($temp_path);
    return $error;
}

sub scan {
    if ($backend ne '' && $backend ne 'markdown') {
        return submit_results({diagnostic => 'unfiled-work check skipped: unsupported backlog backend'});
    }
    if (!$backlog_bound) {
        return submit_results({diagnostic => 'unfiled-work check skipped: cannot resolve the home-local Markdown backlog'});
    }
    my $archive = eval { effective_archive() };
    if (!defined($archive)) {
        return submit_results({diagnostic => 'unfiled-work check skipped: cannot resolve the Markdown archive'});
    }
    my @rows;
    if (!eval {
        push @rows, markdown_rows(read_text("$data/backlog.md", 0), 0);
        push @rows, markdown_rows(read_text($default_archive, 1), 1);
        push @rows, markdown_rows(read_text($archive, 1), 1) if $archive ne $default_archive;
        1;
    }) {
        return submit_results({diagnostic => 'unfiled-work check skipped: cannot read the home-local Markdown backlog or archive'});
    }
    my %ids = map { $_->[0] => 1 } @rows;
    my ($references, $parents) = reference_paths(join("\n", map { $_->[1] } @rows));
    my @unfiled;
    for my $entry (eligible_entries($archive)) {
        my ($path, $id, $directory) = @$entry;
        next if $ids{$id} || $references->{$path} || ($directory && $parents->{$path});
        my $name = eval { utf8_text(substr($path, length($home) + 1)) };
        push @unfiled, $name if defined $name;
    }
    submit_results({unfiled => \@unfiled});
}

sub publish {
    my ($result) = @_;
    if (defined($result->{diagnostic})) {
        my $file = open_private_log();
        write_log($file, $result->{diagnostic}) if $file;
        return;
    }
    my $previous = read_text($ledger, 1);
    my $old = length($previous) ? $json->decode(utf8_text($previous)) : {};
    my (%new, $log_file, $committed);
    for my $name (@{$result->{unfiled}}) {
        my ($first_seen, $logged) = @{$old->{$name} // [$now, JSON::PP::false]};
        if (!$logged && $now - $first_seen >= $grace) {
            if (!defined($committed)) {
                $log_file = open_private_log();
                $committed = committed_alerts($log_file) if $log_file;
                if (!defined($committed)) {
                    undef $log_file;
                    $committed = {};
                }
            }
            my $prefix = 'unfiled-work: path=' . $json->encode($name) . " first_seen=$first_seen age=";
            if ($committed->{$prefix}) {
                $logged = JSON::PP::true;
            } elsif ($log_file && write_log($log_file, $prefix . ($now - $first_seen) . 's')) {
                $committed->{$prefix} = 1;
                $logged = JSON::PP::true;
                my $error = write_packet($name, $now - $first_seen, $first_seen);
                write_log($log_file, "unfiled-work packet not written: $error") if defined $error;
            }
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
    close($temp) or die "Cannot write observation record\n";
    rename($path, $ledger) or die "Cannot publish observation record\n";
}

if ($mode eq '--publish') {
    eval {
        my $claim_pid = read_text("$state/.lock.acquire/pid", 0);
        die "Publication mutex is not held\n" unless $claim_pid eq "$$\n";
        my $payload = do { local $/; <STDIN> };
        die "Stop caller no longer owns publication\n" unless @owner == 4
            && system('bash', "$Bin/fm-unfiled-work-check.sh", '--verify-publication', $state, @owner) == 0;
        publish($json->decode(utf8_text($payload)));
    };
    exec 'bash', "$Bin/fm-unfiled-work-check.sh", '--release-publication', $state;
}
eval { scan(); };
