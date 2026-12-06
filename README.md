# PXDE::IconTheme

Find icon files in Linux desktop themes. This library takes the icon name
or absolute path from a desktop entry and returns a filename. It does not
load or draw the image.

Version **0.001** requires Linux and Perl **5.36 or newer**. There are no
required non-core Perl modules, and no X11, RmlUi, GTK or GLib dependencies.

## Install and test

```sh
perl Makefile.PL
make test
make install
```

The tests create their own temporary icon themes. They do not depend on a
running desktop or the icon themes installed on your system.

For optional filesystem monitoring, install Linux::Event 0.120 or newer:

```sh
cpanm 'Linux::Event@0.120'
PXDE_REQUIRE_ASYNC=1 make test
```

## Find an icon

```perl
use v5.36;
use PXDE::IconTheme;

my $theme = PXDE::IconTheme->new(theme => 'Adwaita');

say $theme->lookup('firefox', size => 32) // 'No icon';
say $theme->lookup('firefox', size => 32, scale => 2) // 'No icon';
```

Choose a theme that is installed on your computer. If you do not choose
one, the library uses hicolor. Missing icons return undef.

The size is the logical size. A size of 32 and scale of 2 means 64 physical
pixels. PNG, SVG and XPM are supported. If your renderer only supports PNG,
pass `formats => ['png']` to new or lookup.

## Find installed themes

```perl
for my $id ($theme->themes) {
    my $info = $theme->theme_info($id);
    say "$id: $info->{name}" unless $info->{hidden};
}
```

The default search paths include the old ~/.icons folder, the XDG user
and system icon folders, and /usr/share/pixmaps. Pass
`paths => ['/path/to/icons', '/other/icons']` to replace this list.

The first index.theme file found describes the whole theme, even if its
icons are spread across several folders. The selected theme is searched
first, then its parents, hicolor, and loose icons in the search paths.
A closer size in a parent does not replace an icon in the selected theme.

## Use with PXDE::DesktopEntry

```perl
use PXDE::DesktopEntry;
my $entry = PXDE::DesktopEntry->new(file => '/path/to/app.desktop');
my $path = $theme->lookup($entry->icon, size => 32);
```

DesktopEntry is not required to use this library. For application icons,
look up the name exactly as supplied. For device icons, you may opt in
to generic dash-separated name fallback with `generic => 1`.

## Cache and watch for changes

Theme data, found icons and missing icons are cached. Call
`$theme->invalidate` to clear them. On lookups, top-level directory
timestamps are checked at most once every five seconds. No background
polling is used.

Linux::Event provides optional inotify support:

```perl
use Linux::Event::Loop;
my $loop = Linux::Event::Loop->new;
my $watch = $theme->watch(
    loop => $loop,
    on_change => sub ($theme) { say 'Icons changed' },
);
$loop->run;
```

The watcher observes search paths and the directories needed by lookups.
It also watches existing ancestors so it can detect folders that did not
exist yet. It does not scan the whole icon collection. A short one-shot
timer groups filesystem events. After each batch the cache is cleared.
External symlink targets are not separately watched. Absolute icon paths
are checked directly every time. Call `$theme->unwatch` to stop.

See `perldoc PXDE::IconTheme` for the full API and `examples/` for
small working scripts.

## Specifications

See [implementation notes](docs/specifications.md).

## License

MIT. Copyright 2026 Joshua S. Day.
