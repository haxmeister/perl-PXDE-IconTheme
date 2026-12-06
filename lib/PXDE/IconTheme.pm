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
    return if $self->{watched}{$path}++;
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
