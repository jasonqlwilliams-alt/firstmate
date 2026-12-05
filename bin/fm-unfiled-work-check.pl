use strict;
use warnings;
use feature 'fc';

use Encode qw(decode encode FB_CROAK LEAVE_SRC);
use Errno qw(ENOENT);
use Fcntl qw(O_APPEND O_CREAT O_NOFOLLOW O_NONBLOCK O_RDONLY O_RDWR SEEK_END);
use File::Basename qw(basename dirname);
use File::Spec;
use File::Temp qw(tempfile);
use FindBin qw($Bin);
use JSON::PP ();
use POSIX qw(strftime tzset);
use Text::Tabs qw(expand);
use Unicode::Normalize qw(NFC NFD);

my ($mode, $state, $now, @owner) = @ARGV;
my ($home, $root, $backend, $backlog_bound);
($home, $root, $backend, $backlog_bound) = splice(@owner, 0, 4) if $mode eq 'scan';
my $data = $ENV{FM_DATA_OVERRIDE};
my $home_alias;
my $log = "$state/turn-gap.log";
my $ledger = "$state/.unfiled-work-seen";
my $packet_inbox = $ENV{FM_UNFILED_PACKET_INBOX} // '';
my $grace = 30 * 60;
my $json = JSON::PP->new->ascii->canonical->allow_nonref;
my $task_id = qr/[A-Za-z0-9_-][A-Za-z0-9._-]*/;
my %directory_names;
my %system_entry = map { $_ => 1 } qw(
  backlog.md done-archive.md note-archive.md captain.md captain-shared.md
  learnings.md memory-archive.md charter.md projects.md secondmates.md system-state.md
  extensions handoff remote-secondmates session-handoffs
);

sub utf8_text {
    return decode('UTF-8', $_[0], FB_CROAK | LEAVE_SRC);
}

sub path_case_key {
    my ($bytes) = @_;
    my $text = eval { utf8_text($bytes) };
    return defined($text) ? NFC(fc(NFD($text))) : "\0$bytes";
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

sub on_disk_component {
    my ($directory, $part) = @_;
    my @requested = lstat("$directory/$part");
    return $part unless @requested;
    return if -l _;
    if (!exists($directory_names{$directory})) {
        opendir(my $dir, $directory) or return $part;
        my %names;
        for my $name (readdir($dir)) {
            next if $name eq '.' || $name eq '..';
            $names{path_case_key($name)}{$name} = 1;
        }
        $directory_names{$directory} = \%names;
    }
    my $names = $directory_names{$directory}{path_case_key($part)} // {};
    return $part if $names->{$part};
    my @aliases;
    for my $name (keys %$names) {
        my @actual = lstat("$directory/$name");
        next unless @actual && !-l _ && $actual[0] == $requested[0] && $actual[1] == $requested[1];
        push @aliases, $name;
    }
    return $aliases[0] if @aliases == 1;
    return;
}

sub home_path_suffix {
    my ($path, $prefix) = @_;
    return unless defined $prefix;
    return substr($path, length($prefix) + 1) if index($path, "$prefix/") == 0;
    my @parts = split m{/}, substr($prefix, 1);
    my ($leading, @aliases) = split m{/}, $path, @parts + 2;
    return unless defined($leading) && $leading eq '' && @aliases == @parts + 1;
    my $suffix = pop @aliases;
    my $parent = '';
    for my $part (@parts) {
        my $alias = shift @aliases;
        if ($alias ne $part) {
            return unless path_case_key($alias) eq path_case_key($part);
            my @requested = lstat("$parent/$alias");
            return unless @requested && ($prefix ne $home || -d _);
            my @actual = lstat("$parent/$part");
            return unless @actual && $actual[0] == $requested[0] && $actual[1] == $requested[1];
        }
        $parent .= "/$part";
    }
    return $suffix;
}

sub home_local_path {
    my ($path) = @_;
    my $suffix = home_path_suffix($path, $home);
    my $alias_suffix = home_path_suffix($path, $home_alias);
    $suffix = $alias_suffix if defined($alias_suffix)
        && (!defined($suffix) || length($alias_suffix) < length($suffix));
    return unless defined $suffix;
    my $resolved = $home;
    for my $part (split m{/+}, $suffix) {
        next if $part eq '';
        return if -e $resolved && !-d $resolved;
        if ($part eq '..') {
            return if $resolved eq $home || !-d $resolved;
            $resolved = dirname($resolved);
        } elsif ($part ne '.') {
            my $name = on_disk_component($resolved, $part);
            return unless defined $name;
            $resolved .= "/$name";
        }
    }
    return $resolved;
}

sub archive_setting {
    my ($path, $follow) = @_;
    my $in_markdown = 0;
    my $archive;
    my %escape = ('"' => '"', '\\' => '\\', b => "\b", t => "\t", n => "\n", f => "\f", r => "\r");
    my $unicode_escape = qr/u([0-9a-fA-F]{4})|U([0-9a-fA-F]{8})/;
    my $escape_code = qr/["\\btnfr]/;
    for my $line (split /\n/, read_text($path, 1, $follow)) {
        if ($line =~ /\A\s*\[/) {
            $in_markdown = $line =~ /\A\s*\[\s*markdown\s*\]\s*(?:#.*)?\z/;
        } elsif ($in_markdown && $line =~ /\A\s*archive\s*=\s*(.*)\z/) {
            my $value = $1;
            if ($value =~ /\A"((?:[^"\\]++|\\(?:$escape_code|$unicode_escape))*)"\s*(?:#.*)?\z/) {
                $archive = $1;
                $archive =~ s{\\(?:($escape_code)|$unicode_escape)}{
                    if (defined $1) {
                        $escape{$1};
                    } else {
                        my $scalar = hex($2 // $3);
                        die "Invalid archive setting\n"
                            if $scalar > 0x10ffff || ($scalar >= 0xd800 && $scalar <= 0xdfff);
                        encode('UTF-8', chr($scalar), FB_CROAK);
                    }
                }eg;
            } elsif ($value =~ /\A'([^']*)'\s*(?:#.*)?\z/) {
                $archive = $1;
            } else {
                die "Invalid archive setting\n";
            }
        }
    }
    return $archive;
}

sub effective_archive {
    my ($default_archive) = @_;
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
    my (@rows, @containers, $in_row, $fence);
    local $Text::Tabs::tabstop = 4;
    my $section = '';
    my $at_block_start = 1;
    my $date = qr/\d{4}-\d{2}-\d{2}/;
    my $dependency = qr/blocked-by:[ \t]+$task_id/;
    my $list_marker = qr/[-+*]|[0-9]{1,9}[.)]/;
    my $thematic_break = qr/\A {0,3}(?:(?:\* *){3,}|(?:- *){3,}|(?:_ *){3,})\z/;
    my $metadata = qr/
          (?:repo|kind|hold):\ [^()]+
        | priority:\ [0-4]
        | hold-kind:\ (?:captain|external|load|parked|future)
        | hold-until:\ $date
        | (?:since|done)\ $date
    /x;
    for my $line (split /\r?\n/, $text) {
        my $body_line = $in_row && $line =~ /\A  (.*)\z/ ? $1 : undef;
        my ($block_line) = expand($line);
        my $depth = 0;
        for my $indent (@containers) {
            my $matched = defined($indent) ? ($block_line =~ s/\A {$indent}// || $block_line =~ /\A *\z/)
                : $block_line =~ s/\A {0,3}> ?//;
            last unless $matched;
            ++$depth;
        }
        my $container_continues = $depth == @containers;
        if (!$container_continues) {
            splice @containers, $depth;
            undef $fence;
        }
        if (defined $fence) {
            undef $fence if $block_line =~ /\A {0,3}(`{3,}+|~{3,}+)[ \t]*\z/ && index($1, $fence) == 0;
            next;
        }
        my $ends_block;
        while (1) {
            $ends_block = $block_line =~ /\A *\z|\A {0,3}#{1,6}(?: |\z)/
                || $block_line =~ $thematic_break
                || (!$at_block_start && $container_continues && $depth == @containers
                    && $block_line =~ /\A {0,3}(?:=+|-+) *\z/);
            last if $ends_block;
            if ($block_line =~ s/\A {0,3}> ?//) {
                push @containers, undef;
            } elsif ($block_line =~ s/\A( {0,3}(?:$list_marker))( {1,4}(?! )| |\z)//) {
                push @containers, length($1) + (length($2) || 1);
            } else {
                last;
            }
        }
        if (!$ends_block && $block_line =~ /\A {4}/ && ($at_block_start || $depth < @containers)) {
            $at_block_start = 1;
            next;
        }
        $at_block_start = $ends_block;
        if ($block_line =~ /\A {0,3}(?:(`{3,}+)[^`]*|(~{3,}+).*)\z/) {
            $fence = $1 // $2;
            $at_block_start = 1;
            $in_row = 0 unless defined $body_line;
            next;
        }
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
        } elsif (defined $body_line) {
            $rows[-1][1] .= "\n$body_line";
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
    my %excluded = map { $_ => 1 } grep { defined } map { home_local_path("$data/$_") } keys %system_entry;
    $excluded{$archive} = 1;
    my @entries;
    for my $name (sort readdir($dir)) {
        next if $name =~ /\A\./ || $name =~ /\Astatus-report-\d{4}-\d{2}-\d{2}\.md\z/;
        my $path = "$data/$name";
        next if $excluded{$path} || -l $path;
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
    my $text = utf8_text($_[0]);
    my @paths = (basename($data), $data);
    push @paths, $home_alias . substr($data, length($home)) if defined $home_alias;
    my @prefixes = grep { defined } map { eval { utf8_text($_) } } @paths;
    my $prefix = join('|', map { quotemeta($_) } @prefixes);
    my $start = @prefixes ? qr{(?:\./)?(?:$prefix)/}iu : qr{(?!)};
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
        | (?<!\x60)(?<ticks>\x60++)(?<code>[^\r\n]*?)(?<!\x60)\k<ticks>(?!\x60)
        | <(?<angle>[^<>\r\n]*)>
        | "(?<double>[^"\r\n]*)"
        | (?<!(?u:\w))'(?<single>[^'\r\n]*)'
        | (?<external>(?<![\w.+-])(?:[A-Za-z][A-Za-z0-9+.-]*:)?//[^\s\x60<>"']+)
        | (?<![/%.-])(?:(?=\*)|(?<!(?u:[\w*])))
          (?:(?<![\\*])(?<emphasis>\*{1,3}|_{1,3}))?
          (?<bare>$start(?:
                (?(<emphasis>)
                    (?:(?!\k<emphasis>(?![\w*_]))[^\s\x60<>()"\\])++
                  | [^\s\x60<>()"\\]++
                )
              | $backslash | (?&balanced)
          )++)
          (?(<emphasis>)\k<emphasis>(?![\w*_]))
    }gxa) {
        next if defined $+{external};
        my $bare = $+{bare};
        my $link = $+{link} // $+{link_angle};
        my $literal = $+{code} // $+{angle} // $+{double} // $+{single};
        next if defined($literal) && $literal !~ m{\A$start};
        my $path = encode('UTF-8', $link // $literal // $bare);
        if (defined $link) {
            $path =~ s/$escape/$1/g;
            next if $path =~ m{\A(?:[A-Za-z][A-Za-z0-9+.-]*:|//)};
            $path =~ s/[?#].*\z//;
            $path =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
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
        if ($line =~ /\A\[[^\]]+\] (unfiled-work: path="(?:[^"\\]|\\.)*" first_seen=\d+ age=)(\d+)s( packet=pending)?\n\z/) {
            $committed{$1} = defined($3) ? 0 + $2 : undef;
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

sub random_packet_event {
    open(my $random, '<:raw', '/dev/urandom') or return;
    my $bytes = '';
    while (length($bytes) < 12) {
        my $read = sysread($random, my $chunk, 12 - length($bytes));
        return unless $read;
        $bytes .= $chunk;
    }
    return unpack('H*', $bytes);
}

sub prepare_packet {
    my ($pending) = @_;
    my ($attempt, $alert_age) = @$pending;
    my $event = $pending->[3] //= random_packet_event();
    return unless defined($event) && -d $packet_inbox;
    my $label = ascii_text(basename($ENV{FM_HOME}));
    my $minutes = int($alert_age / 60);
    my $packet_id = "pkt-unfiled-work-$event";
    $packet_id .= "-$attempt" if $attempt;
    my $dest = "$packet_inbox/$packet_id.md";
    my $occupied = lstat($dest);
    $pending->[2] = 0 + $now unless $occupied;
    my $created_at = $pending->[2];
    return ($dest, undef, $occupied) unless defined $created_at;
    my $created = do {
        local $ENV{TZ} = 'America/Los_Angeles';
        tzset();
        my $stamp = strftime('%Y-%m-%dT%H:%M:%S', localtime($created_at));
        $stamp;
    };
    tzset();
    my $dedupe = $json->encode("fm:unfiled-work:$event");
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
        '- entry: unfiled data note',
        "- age_minutes: $minutes",
        '');
    return ($dest, $packet, $occupied);
}

sub packet_matches {
    my ($path, $packet) = @_;
    return unless sysopen(my $file, $path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    return unless -f $file;
    my $limit = length($packet) + 1;
    my $bytes = '';
    while (length($bytes) < $limit) {
        my $offset = length($bytes);
        my $count = sysread($file, $bytes, $limit - $offset, $offset);
        return unless defined $count;
        last unless $count;
    }
    return $bytes eq $packet;
}

sub write_packet {
    my ($pending, $dest, $packet, $occupied) = @_;
    return 'could not generate a packet ID' unless defined $pending->[3];
    return 'inbox directory is missing' unless defined $dest;
    my $error = 'packet name already exists';
    if (!$occupied && !lstat($dest)) {
        my ($temp, $temp_path) = eval { tempfile('.fm-unfiled-work.XXXXXX', DIR => $state, UNLINK => 0) };
        return 'could not create a temp file' unless $temp;
        if (!((print {$temp} $packet) && close($temp))) {
            $error = 'could not write the packet';
        } else {
            $error = system('cp', '-n', '--', $temp_path, $dest) == 0
                ? 'could not verify the copied packet' : 'could not copy the packet into place';
        }
        unlink($temp_path);
    }
    return if defined($packet) && packet_matches($dest, $packet);
    ++$pending->[0];
    $pending->[2] = undef;
    return $error;
}

sub scan {
    if ($backend ne '' && $backend ne 'markdown') {
        return submit_results({diagnostic => 'unfiled-work check skipped: unsupported backlog backend'});
    }
    if (!$backlog_bound) {
        return submit_results({diagnostic => 'unfiled-work check skipped: cannot resolve the home-local Markdown backlog'});
    }
    my $configured_home = File::Spec->rel2abs($ENV{FM_HOME});
    if ($configured_home ne $home) {
        my @configured = stat($configured_home);
        my @canonical = stat($home);
        if (@configured && @canonical && -d _ && $configured[0] == $canonical[0] && $configured[1] == $canonical[1]) {
            $home_alias = $configured_home;
        }
    }
    my $resolved_data = home_local_path($data);
    if (!defined($resolved_data)) {
        return submit_results({diagnostic => 'unfiled-work check skipped: cannot resolve the home-local Markdown backlog'});
    }
    $data = $resolved_data;
    my $default_archive = home_local_path("$data/done-archive.md") // "$data/done-archive.md";
    my $archive = eval { effective_archive($default_archive) };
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

sub save_observations {
    my ($records, $saved) = @_;
    my $updated = $json->encode($records);
    return if $updated eq $$saved;
    if (%$records) {
        my ($temp, $path) = tempfile('.unfiled-work-seen.XXXXXX', DIR => $state, UNLINK => 1);
        print {$temp} $updated or die "Cannot write observation record\n";
        close($temp) or die "Cannot write observation record\n";
        rename($path, $ledger) or die "Cannot publish observation record\n";
    } else {
        unlink($ledger);
    }
    $$saved = $updated;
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
    my $saved = $json->encode($old);
    my $packet_configured = $packet_inbox =~ m{\A/};
    my (%new, $log_file, $committed);
    my @pending_names;
    for my $name (@{$result->{unfiled}}) {
        my ($first_seen, $logged, $pending) = @{$old->{$name} // [$now, JSON::PP::false]};
        $pending = undef unless ref($pending) eq 'ARRAY';
        my $age = $now - $first_seen;
        if (!$logged && $age >= $grace) {
            if (!defined($committed)) {
                $log_file = open_private_log();
                $committed = committed_alerts($log_file) if $log_file;
                if (!defined($committed)) {
                    undef $log_file;
                    $committed = {};
                }
            }
            my $prefix = 'unfiled-work: path=' . $json->encode($name) . " first_seen=$first_seen age=";
            if (exists($committed->{$prefix})) {
                $logged = JSON::PP::true;
                $pending = [0, $committed->{$prefix}] if defined($committed->{$prefix});
            } elsif ($log_file && write_log($log_file, $prefix . $age . 's' . ($packet_configured ? ' packet=pending' : ''))) {
                $logged = JSON::PP::true;
                $pending = [0, $age] if $packet_configured;
            }
        }
        $new{$name} = [$first_seen, $logged, $pending];
        push @pending_names, $name if $pending && $packet_configured;
    }
    save_observations(\%new, \$saved);
    return unless @pending_names;
    my @deliveries = map { [$_, prepare_packet($new{$_}[2])] } @pending_names;
    save_observations(\%new, \$saved);
    for my $delivery (@deliveries) {
        my ($name, @packet) = @$delivery;
        my $error = write_packet($new{$name}[2], @packet);
        if (defined $error) {
            $log_file //= open_private_log();
            write_log($log_file, "unfiled-work packet not written: $error") if $log_file;
        } else {
            $new{$name}[2] = undef;
        }
    }
    save_observations(\%new, \$saved);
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
