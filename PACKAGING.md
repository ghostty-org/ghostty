# Packaging Ghostty for Distribution

Ghostty relies on downstream package maintainers to distribute Ghostty to
end-users. This document provides guidance to package maintainers on how to
package Ghostty for distribution.

If you are packaging libghostty-vt, the terminal emulation library, see
[`PACKAGING-LIBGHOSTTY.md`](PACKAGING-LIBGHOSTTY.md) instead.

> [!IMPORTANT]
>
> This document is only accurate for the Ghostty source alongside it.
> **Do not use this document for older or newer versions of Ghostty!** If
> you are reading this document in a different version of Ghostty, please
> find the `PACKAGING.md` file alongside that version.

## Source Tarballs

Source tarballs with stable checksums are available for tagged releases
at `release.files.ghostty.org` in the following URL format where
`VERSION` is the version number with no prefix such as `1.0.0`:

```
https://release.files.ghostty.org/VERSION/ghostty-VERSION.tar.gz
https://release.files.ghostty.org/VERSION/ghostty-VERSION.tar.gz.minisig
```

Signature files are signed with
[minisign](https://jedisct1.github.io/minisign/)
using the following public key:

```
RWQlAjJC23149WL2sEpT/l0QKy7hMIFhYdQOFy0Z7z7PbneUgvlsnYcV
```

**Tip source tarballs** are available on the
[GitHub releases page](https://github.com/ghostty-org/ghostty/releases/tag/tip).
Use the `ghostty-source.tar.gz` asset and _not the GitHub auto-generated
source tarball_. These tarballs are generated for every commit to
the `main` branch and are not associated with a specific version.

> [!WARNING]
>
> Source tarballs are _not the same_ as a Git checkout. Source tarballs
> contain some preprocessed files that allow building Ghostty with less
> dependencies. If you are building Ghostty from a Git checkout, the
> steps below are the same but they may require additional dependencies
> not listed here. See the `README.md` for more information on building
> from a Git checkout.
>
> For everyone except Ghostty developers, please use the source tarballs.
> We generate tip source tarballs for users following the development
> branch.

## Zig Version

[Zig](https://ziglang.org) is required to build Ghostty. Prior to Zig 1.0,
Zig releases often have breaking changes. Ghostty requires specific Zig versions
depending on the Ghostty version in order to build. To make things easier for
package maintainers, Ghostty always uses some _released_ version of Zig.

To find the version of Zig required to build Ghostty, check the
`minimum_zig_version` field in `build.zig.zon`. You don't need to know Zig
to extract this information. This version will always be an official
released version of Zig. The build stops with an error if your Zig doesn't
match: the major and minor versions must be the same, and any patch
version at least as new is accepted.

For example, at the time of writing this document, Ghostty requires Zig
0.17.0. Any Zig 0.17.x works, but Zig 0.16 and Zig 0.18 do not.

## Building Ghostty

The following is a standard example of how to build Ghostty _for system
packages_. This is not the recommended way to build Ghostty for your
own system. For that, see the primary README.

1. First, we fetch our dependencies from the internet into a cached directory.
   This is the only step that requires internet access:

```sh
ZIG_GLOBAL_CACHE_DIR=/tmp/offline-cache ./nix/build-support/fetch-zig-cache.sh
```

2. Next, we build Ghostty. This step requires no internet access:

```sh
DESTDIR=/tmp/ghostty \
zig build \
  --prefix /usr \
  --system /tmp/offline-cache/p \
  -Doptimize=ReleaseFast \
  -Dcpu=baseline
```

The build options are covered in the next section, but this will build
and install Ghostty to `/tmp/ghostty` with the prefix `/usr` (i.e. the
binary will be at `/tmp/ghostty/usr/bin/ghostty`). This style is common
for system packages which separate a build and install step, since the
install step can then be done with a `mv` or `cp` command (from `/tmp/ghostty`
to wherever the package manager expects it).

### Build Options

Ghostty uses the Zig build system. You can see all available build options by
running `zig build --help`. The following are options that are particularly
relevant to package maintainers:

- `--prefix`: The installation prefix. Combine with the `DESTDIR` environment
  variable to install to a temporary directory for packaging.

- `--system`: The path to the offline cache directory. This disables
  any package fetching from the internet. This flag also triggers all
  dependencies to be dynamically linked by default. This flag also makes
  the binary a PIE (Position Independent Executable) by default (override
  with `-Dpie`).

- `-Doptimize=ReleaseFast`: Build with optimizations enabled and safety checks
  disabled. This is the recommended build mode for distribution. I'd prefer
  a safe build but terminal emulators are performance-sensitive and the
  safe build is currently too slow. I plan to improve this in the future.
  Other build modes are available: `Debug`, `ReleaseSafe`, and `ReleaseSmall`.

- `-Dcpu=baseline`: Build for the "baseline" CPU of the target architecture.
  This avoids building for newer CPU features that may not be available on
  all target machines.

- `-Dtarget=$arch-$os-$abi`: Build for a specific target triple. This is
  often necessary for system packages to specify a specific minimum Linux
  version, glibc, etc. Run `zig targets` to a get a full list of available
  targets.

- `-Dinstalled-exe-path=$prefix/bin/ghostty`: The absolute path the
  `ghostty` executable will be installed at, written into the desktop file,
  D-Bus service and systemd user service on Linux. The build can't work this
  out from `--prefix` itself. Without it, those files name the executable
  alone (`ghostty`), and systemd only looks for that in standard directories
  such as `/usr/bin` and `/usr/local/bin`. Set it for any other prefix, and
  leave `DESTDIR` out of it.

## Default Terminal on Linux

Desktops launch programs whose desktop file sets `Terminal=true` in a
terminal emulator, and there are two ways to choose which one. Ghostty
supports both.

### Terminal Intent

Ghostty implements the freedesktop
[Terminal Intent](https://specifications.freedesktop.org/terminal-intent/latest/),
`org.freedesktop.Terminal1`, a D-Bus interface for running a program in a
new terminal window. GLib uses it for `Terminal=true` programs starting with
GLib 2.92; earlier versions of GLib don't use it.

The intent depends on files the build installs under the prefix:

- `share/applications/com.mitchellh.ghostty.desktop`, which declares
  `Implements=org.freedesktop.Terminal1;` and `DBusActivatable=true`.
- `share/dbus-1/services/com.mitchellh.ghostty.service`, which lets D-Bus
  start Ghostty when the desktop calls the intent.

Both must be installed where the desktop and the D-Bus session bus look for
them (the `applications` and `dbus-1/services` directories of
`$XDG_DATA_DIRS`), and the `Exec` lines in them must find the `ghostty`
executable (see `-Dinstalled-exe-path` above). Debug and `ReleaseSafe`
builds use the ID `com.mitchellh.ghostty-debug` instead, so they don't
conflict with a release build.

The default terminal for the intent is chosen with the freedesktop
[Application Intents](https://specifications.freedesktop.org/intent-apps/latest/)
`intentapps.list` file. A user can choose Ghostty in
`~/.config/intentapps.list`:

```ini
[Default Applications]
org.freedesktop.Terminal1=com.mitchellh.ghostty.desktop;
```

Several desktop IDs can be listed, separated by `;`, and the first one that
is installed and implements the intent is used. A file named after the
desktop, such as `~/.config/gnome-intentapps.list`, takes precedence over
`intentapps.list`. A distribution can set a system-wide default in
`intentapps.list` under `$XDG_CONFIG_DIRS` or in the `applications`
directory of `$XDG_DATA_DIRS`.

Without an `intentapps.list` default, GLib finds the terminals that
implement the intent only through the `intent.cache` file that
`update-desktop-database` writes in each `applications` directory, starting
with desktop-file-utils 0.29. It doesn't read the `Implements` lines of the
desktop files itself. Packages should run `update-desktop-database` after
installing Ghostty's desktop file, as they usually do already.

### xdg-terminal-exec

[xdg-terminal-exec](https://github.com/Vladimir-csp/xdg-terminal-exec)
chooses a terminal from its own `xdg-terminals.list` files, and GLib runs it
for `Terminal=true` programs when it is installed and there is no intent
terminal (which is always the case before GLib 2.92). Ghostty's desktop file
has the `X-TerminalArg*` keys it uses to pass the command, title, working
directory and so on. A user can choose Ghostty in
`~/.config/xdg-terminals.list`, which lists one desktop ID per line:

```
com.mitchellh.ghostty.desktop
```

`xdg-terminal-exec --print-id` shows which terminal it will run.
