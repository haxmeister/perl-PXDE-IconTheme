# Release guide

Version: 0.001

The same source archive can be used for GitHub and CPAN.

## Build and check the archive

Start with a clean checkout of main. Use Linux and Perl 5.36 or newer.
Install Linux::Event 0.120 or newer to run all tests.

```sh
perl Makefile.PL
PXDE_REQUIRE_ASYNC=1 make test
podchecker lib/PXDE/IconTheme.pm lib/PXDE/IconTheme/Monitor.pm
PXDE_REQUIRE_ASYNC=1 make disttest
make dist
perl tools/check-dist.pl PXDE-IconTheme-0.001.tar.gz

stage=$(mktemp -d)
make pure_install DESTDIR="$stage"
perl tools/check-install.pl "$stage"
rm -rf -- "$stage"
```

The archive check compares the file list with MANIFEST and looks for
unwanted build files. The install check loads both modules from a
temporary install folder and tests a lookup.

Check that the CI jobs for Perl 5.36, 5.40, and 5.44 pass on the release
commit. Also check that the version in the module and Changes agree.

## Publish on GitHub

After the checks pass, make a tag named v0.001 at the release commit.
Create a GitHub release for that tag and attach PXDE-IconTheme-0.001.tar.gz.
Use the release notes below. Do not use GitHub's automatic source zip
as the CPAN archive.

## Publish on CPAN

Upload the same PXDE-IconTheme-0.001.tar.gz file using PAUSE.
The first upload of a new module may need the normal PAUSE indexing
and permission checks. Check the indexing report after upload.
Do not include MYMETA files, a generated Makefile, or blib in the archive.

## Release notes

PXDE::IconTheme 0.001 is the first release of a pure Perl library for
finding icon files in Linux desktop themes.

- Find icons using Freedesktop theme search rules, XDG paths, theme
  inheritance, hicolor, and loose icon fallback.
- Match fixed, scalable, and threshold sizes, including high-DPI scales.
- Resolve PNG, SVG, and XPM filenames, with optional format limits.
- Accept absolute icon paths from desktop entries.
- Cache theme data, found icons, and missing icons.
- Clear the cache manually or use optional Linux::Event file watching.
- Includes examples, full API documentation, and isolated tests.

Requires Linux and Perl 5.36 or newer. No non-core modules are needed
for basic use. File watching needs Linux::Event 0.120 or newer.
