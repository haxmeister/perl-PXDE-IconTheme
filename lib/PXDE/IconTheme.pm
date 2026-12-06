package PXDE::IconTheme;
use v5.36;
use Carp qw(croak);
use Encode qw(decode FB_CROAK);
use File::Basename qw(dirname);
use File::Spec;
use Storable qw(dclone);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

our $VERSION = '0.001';

sub _absolute ($path) {
    defined($path) && !ref($path) && $path =~ m{\A/} && $path !~ /\0/;
}
sub _theme_name ($name) {
    defined($name) && !ref($name) && $name =~ /\A[A-Za-z0-9_.+-]+\z/
        && $name ne '.' && $name ne '..';
}
sub _directory ($path) {
    defined($path) && length($path) && $path !~ /[\x00-\x1f\\]/
        && !grep { $_ eq '' || $_ eq '.' || $_ eq '..' } split m{/}, $path, -1;
}
sub _positive ($n) {
    defined($n) && !ref($n) && $n =~ /\A[0-9]{1,9}\z/ && $n > 0;
}
sub _unique (@items) {
    my %seen;
    return grep { !$seen{$_}++ } @items;
}

sub default_paths ($class) {
    my $home = $ENV{HOME};
    my $data = $ENV{XDG_DATA_HOME};
    $data = _absolute($home) ? "$home/.local/share" : undef
        unless defined($data) && length($data);
    my $dirs = $ENV{XDG_DATA_DIRS};
    $dirs = '/usr/local/share:/usr/share' unless defined($dirs) && length($dirs);
    return _unique(
        (_absolute($home) ? ("$home/.icons") : ()),
        (map { File::Spec->catdir($_, 'icons') }
            grep { _absolute($_) } ($data, split /:/, $dirs)),
        '/usr/share/pixmaps',
    );
}

sub new ($class, %opts) {
    my $theme = delete($opts{theme}) // 'hicolor';
    croak 'Invalid theme name' unless _theme_name($theme);
    my $paths = delete($opts{paths}) // [$class->default_paths];
    croak 'paths must be an array reference of absolute paths'
        unless ref($paths) eq 'ARRAY' && !grep { !_absolute($_) } @$paths;
    my $formats = _formats(delete($opts{formats}) // [qw(png svg xpm)]);
    croak 'Unknown options: ' . join(', ', sort keys %opts) if %opts;
    return bless {
        theme => $theme, paths => [_unique(map { File::Spec->canonpath($_) } @$paths)],
        formats => $formats, metadata => {}, results => {}, stamps => {}, watched => {},
    }, $class;
}

sub _formats ($formats) {
    croak 'formats must be a nonempty array reference of png, svg or xpm'
        unless ref($formats) eq 'ARRAY' && @$formats &&
            !grep { !defined($_) || ref($_) || $_ !~ /\A(?:png|svg|xpm)\z/ } @$formats;
    my %allowed = map { $_ => 1 } @$formats;
    return [grep { $allowed{$_} } qw(png svg xpm)];
}

sub theme ($self) { $self->{theme} }
sub paths ($self) { $self->{paths}->@* }

sub _stamp ($path) {
    my @st = Time::HiRes::stat($path);
    return @st ? join(':', @st[0,1,9,10]) : '';
}
sub _track ($self, $path) {
    return if exists $self->{watched}{$path};
    $self->{watched}{$path} = 1;
    $self->{monitor}->_track($path) if $self->{monitor};
}
sub _top ($self, $path) {
    $self->_track($path);
    $self->{stamps}{$path} //= _stamp($path);
}
sub _fresh ($self) {
    my $now = clock_gettime(CLOCK_MONOTONIC);
    return if defined($self->{last_check}) && $now - $self->{last_check} < 5;
    $self->{last_check} = $now;
    $self->_top($_) for $self->paths;
    for my $path (keys $self->{stamps}->%*) {
        my $stamp = _stamp($path);
        if ($stamp ne $self->{stamps}{$path}) {
            $self->invalidate;
            last;
        }
    }
}
sub invalidate ($self) {
    $self->{metadata} = {};
    $self->{results} = {};
    $self->{stamps} = {};
    delete $self->{last_check};
    return;
}

sub _read_index ($file) {
    open my $fh, '<:raw', $file or return;
    my $raw = do { local $/; <$fh> };
    close $fh;
    return unless defined $raw;
    my $text = eval { decode('UTF-8', $raw, FB_CROAK) };
    return if $@;
    my (%groups, $group);
    for my $line (split /\n/, $text) {
        $line =~ s/\r\z//;
        next if $line =~ /\A\s*(?:#|\z)/;
        if ($line =~ /\A\s*\[([^\[\]\x00-\x1f]+)\]\s*\z/) {
            $group = $1;
            return if !%groups && $group ne 'Icon Theme';
            return if exists $groups{$group};
            $groups{$group} = {};
        }
        elsif (defined($group) && $line =~ /\A\s*([^=\s]+)\s*=\s*(.*?)\s*\z/) {
            return if exists $groups{$group}{$1};
            $groups{$group}{$1} = $2;
        }
        else { return }
    }
    return \%groups;
}
sub _list ($value) {
    return () unless defined $value;
    return grep { length } map { s/\A\s+|\s+\z//gr } split /,/, $value;
}
sub _range ($dir, $kv) {
    return unless $kv && _positive($kv->{Size});
    my $size = 0 + $kv->{Size};
    my $scale = $kv->{Scale} // 1;
    return unless _positive($scale);
    my $type = $kv->{Type} // 'Threshold';
    my ($min, $max) = ($size, $size);
    if ($type eq 'Scalable') {
        ($min, $max) = ($kv->{MinSize} // $size, $kv->{MaxSize} // $size);
        return unless _positive($min) && _positive($max) && $min <= $size && $size <= $max;
    }
    elsif ($type eq 'Threshold') {
        my $threshold = $kv->{Threshold} // 2;
        return unless $threshold =~ /\A[0-9]{1,9}\z/;
        ($min, $max) = ($size - $threshold, $size + $threshold);
    }
    elsif ($type ne 'Fixed') { return }
    return { dir => $dir, size => $size, scale => 0+$scale, type => $type,
        min => 0+$min, max => 0+$max, context => $kv->{Context} };
}

sub _metadata ($self, $name) {
    return $self->{metadata}{$name} if exists $self->{metadata}{$name};
    my $file;
    for my $root ($self->paths) {
        my $dir = "$root/$name";
        $self->_top($dir);
        $file //= "$dir/index.theme" if -f "$dir/index.theme";
    }
    my $result;
    if (defined $file) {
        my $groups = _read_index($file);
        my $head = $groups ? $groups->{'Icon Theme'} : undef;
        if ($head && defined($head->{Name}) && length($head->{Name})
            && exists($head->{Comment}) && exists($head->{Directories})) {
            my @dirs;
            for my $dir (_unique(_list($head->{Directories}), _list($head->{ScaledDirectories}))) {
                next unless _directory($dir);
                my $range = _range($dir, $groups->{$dir});
                push @dirs, $range if $range;
            }
            $result = {
                id => $name, name => $head->{Name}, comment => $head->{Comment},
                hidden => ($head->{Hidden} // '') eq 'true' ? 1 : 0,
                index => $file, inherits => [grep { _theme_name($_) } _list($head->{Inherits})],
                directories => \@dirs,
            };
        }
    }
    return $self->{metadata}{$name} = $result;
}
sub theme_info ($self, $name = $self->{theme}) {
    croak 'Invalid theme name' unless _theme_name($name);
    $self->_fresh;
    my $info = $self->_metadata($name);
    return $info ? dclone($info) : undef;
}
sub themes ($self) {
    $self->_fresh;
    my %names;
    for my $root ($self->paths) {
        opendir my $dh, $root or next;
        for my $name (readdir $dh) {
            next unless _theme_name($name) && -d "$root/$name";
            $names{$name} = 1;
        }
        closedir $dh;
    }
    return grep { $self->_metadata($_) } sort keys %names;
}
sub _walk ($self, $name, $seen, $out) {
    return if $name eq 'hicolor' || $seen->{$name}++;
    my $meta = $self->_metadata($name) // return;
    push @$out, $meta;
    $self->_walk($_, $seen, $out) for $meta->{inherits}->@*;
}
sub _chain ($self) {
    my (@out, %seen);
    $self->_walk($self->{theme}, \%seen, \@out);
    my $fallback = $self->_metadata('hicolor');
    push @out, $fallback if $fallback;
    return @out;
}
sub _in_directory ($self, $dir, $name, $formats) {
    $self->_track($dir);
    for my $ext (@$formats) {
        my $file = "$dir/$name.$ext";
        return $file if -f $file && -r _;
    }
    return;
}
sub _in_theme ($self, $meta, $name, $size, $scale, $formats) {
    my ($best, $distance);
    my $pixels = $size * $scale;
    # Directory order precedes base path and format order.
    for my $dir ($meta->{directories}->@*) {
        next unless $dir->{scale} == $scale && $size >= $dir->{min} && $size <= $dir->{max};
        for my $root ($self->paths) {
            my $file = $self->_in_directory("$root/$meta->{id}/$dir->{dir}", $name, $formats);
            return $file if defined $file;
        }
    }
    for my $dir ($meta->{directories}->@*) {
        my ($lo, $hi) = map { $_ * $dir->{scale} } ($dir->{min}, $dir->{max});
        my $d = $pixels < $lo ? $lo - $pixels : $pixels > $hi ? $pixels - $hi : 0;
        next if defined($distance) && $d >= $distance;
        for my $root ($self->paths) {
            my $file = $self->_in_directory("$root/$meta->{id}/$dir->{dir}", $name, $formats);
            next unless defined $file;
            ($best, $distance) = ($file, $d);
            last;
        }
    }
    return $best;
}
sub _resolve ($self, $names, $size, $scale, $formats) {
    for my $meta ($self->_chain) {
        for my $name (@$names) {
            my $file = $self->_in_theme($meta, $name, $size, $scale, $formats);
            return $file if defined $file;
        }
    }
    for my $name (@$names) {
        for my $root ($self->paths) {
            my $file = $self->_in_directory($root, $name, $formats);
            return $file if defined $file;
        }
    }
    return;
}
sub lookup ($self, $name, %opts) {
    return undef unless defined($name) && !ref($name) && length($name) && $name !~ /\0/;
    my $size = delete($opts{size}) // 48;
    my $scale = delete($opts{scale}) // 1;
    croak 'size and scale must be positive integers' unless _positive($size) && _positive($scale);
    my $formats = exists($opts{formats}) ? _formats(delete $opts{formats}) : $self->{formats};
    my $generic = delete($opts{generic}) // 0;
    croak 'Unknown lookup options: ' . join(', ', sort keys %opts) if %opts;
    $self->_fresh;
    # Desktop entries may point to an absolute filename. Do not reinterpret it.
    if (_absolute($name)) {
        my ($ext) = $name =~ /\.([^.\/]+)\z/;
        return undef unless defined($ext) && grep { $_ eq $ext } @$formats;
        return -f $name && -r _ ? $name : undef;
    }
    # Accept actual installed application names, including mixed-case app IDs.
    return undef if $name =~ m{[/\\\x00-\x20\x7f]} || $name eq '.' || $name eq '..';
    my $key = join "\0", $name, 0+$size, 0+$scale, $generic ? 1 : 0, @$formats;
    return $self->{results}{$key} if exists $self->{results}{$key};
    my @names = ($name);
    if ($generic) {
        my $short = $name;
        push @names, $short while $short =~ s/-[^-]+\z// && length($short);
    }
    return $self->{results}{$key} = $self->_resolve(\@names, $size, $scale, $formats);
}

sub watch ($self, %opts) {
    croak 'Already watching' if $self->{monitor};
    require PXDE::IconTheme::Monitor;
    return $self->{monitor} = PXDE::IconTheme::Monitor->new(theme => $self, %opts);
}
sub unwatch ($self) {
    $self->{monitor}->cancel if $self->{monitor};
    return;
}
sub DESTROY ($self) { $self->unwatch }

1;

__END__

=head1 NAME

PXDE::IconTheme - Find icon files in Linux desktop themes

=head1 SYNOPSIS

    use v5.36;
    use PXDE::IconTheme;

    my $theme = PXDE::IconTheme->new(theme => 'Adwaita');
    my $file = $theme->lookup('firefox', size => 32);
    my $hd = $theme->lookup('firefox', size => 32, scale => 2);

    say $file // 'No icon found';

=head1 DESCRIPTION

Find the file for an icon name or an absolute icon path. The library
does not open images or draw them. It works with no running desktop and
needs no GUI library. Linux and Perl 5.36 or newer are required.

=head1 METHODS

=head2 new

    my $theme = PXDE::IconTheme->new(
        theme   => 'Adwaita',
        formats => ['png', 'svg'],
    );

C<theme> is the case-sensitive folder name of the theme. It defaults to
C<hicolor>. C<paths> is an optional array reference of absolute icon
folders, in search order. It replaces the default list. C<formats> limits
the file types; the default is PNG, SVG and XPM, in that order.

=head2 default_paths

Returns a list of the default search folders. The old C<$HOME/.icons>
folder comes first, then C<$XDG_DATA_HOME/icons>, each C<XDG_DATA_DIRS>
folder with C</icons> added, and C</usr/share/pixmaps>. Empty XDG variables
use their standard defaults; relative paths are ignored.

=head2 paths, theme

Return the search paths as a list, or the selected theme name.

=head2 themes

Returns sorted theme IDs with readable, usable index files. Hidden
themes are included; use C<theme_info> to check whether to show them.

=head2 theme_info

    my $info = $theme->theme_info('Adwaita');

Returns a copy of the theme data, or C<undef>. Omit the name to use the
selected theme. The hash has C<id>, C<name>, C<comment>, C<hidden>,
C<index> (the filename), C<inherits> (an array reference of parent names),
and C<directories> (an array reference of hashes with C<dir>, C<size>,
C<scale>, C<type>, C<min>, C<max> and C<context>).

The first index file in search order controls the whole theme. A broken
index is ignored as a theme, not replaced with a lower-priority index.
Bad directory entries are skipped. Missing or circular parents do not
stop the search.

=head2 lookup

    my $path = $theme->lookup('folder', size => 32, scale => 2);
    my $png = $theme->lookup('folder', formats => ['png']);

Returns a readable regular file path, or C<undef>. C<size> and C<scale>
are positive integers and default to 48 and 1. The scale is the screen
scale, not part of the logical size. A size of 32 at scale 2 means
64 physical pixels. The format list is a restriction, not a preference
order; PNG, SVG and XPM keep their standard order.

The selected theme wins even if a parent has a better size. Within
each theme, exact size and scale matches win, then closest physical
size. Ties follow index directory order, search path order, and format
order. Parents are visited in order, then hicolor, then loose icons.

A name is normally a basename with no file extension added by the caller.
An absolute filename is checked directly, including the format restriction.
The library accepts mixed-case application IDs. It does not guess generic
app names or strip extensions from names.

For devices or other icons where generic names are appropriate, use
C<generic =E<gt> 1>. It tries less specific dash-separated names in each
theme before moving to its parents. Do not enable this for application
icons or MIME types unless that is the behavior you want.

=head2 invalidate

Clear all cached theme data, hits and misses. Call after an icon change
if you need to see it right away. The library also checks the timestamps
of the top-level icon and known theme folders on lookup, at most once
every five seconds. There is no periodic timer. Installers should touch
the top-level theme folder after changes.

=head2 watch

    use Linux::Event::Loop;
    my $loop = Linux::Event::Loop->new;
    my $watch = $theme->watch(
        loop => $loop,
        on_change => sub ($theme) { say 'Icon cache cleared' },
    );
    $loop->run;

Optional: requires Linux::Event 0.120 or newer. Uses inotify to watch
search paths, theme roots and icon directories visited by lookup,
including existing ancestors of missing paths. It does not walk entire
icon collections. It clears the cache after a short batch of events.

C<coalesce> sets the batch time in seconds (default 0.05).
C<on_change> is optional and receives the theme object after a clear.
C<on_error> receives the watch handle and an error string; without it,
errors are thrown. A watch error stops the watcher. Queue overflow
clears all cached data and checks the watched paths again.

Keep the event loop running to receive changes. The theme owns the
watch handle. External symlink targets and absolute icon paths outside
the search paths are not watched. Absolute file lookups are not cached.
Use C<invalidate> if changes are made outside the watched paths.

=head2 unwatch

Stop watching. You can also call C<cancel> on the watch handle.
See L<PXDE::IconTheme::Monitor>.

=head1 SEE ALSO

L<https://specifications.freedesktop.org/icon-theme/latest/>,
L<https://specifications.freedesktop.org/icon-naming/latest/>,
L<https://specifications.freedesktop.org/basedir/latest/>,
L<Linux::Event>

=head1 LICENSE

MIT. Copyright 2026 Joshua S. Day.

=cut
