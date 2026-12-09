# WayStep

WayStep is a Wayland compositor based on Window Maker 0.96.0. It began as
a pixel-exact reimplementation of Window Maker and now goes its own way
where Wayland calls for it. It keeps its configuration in the XDG
directories (`~/.config/waystep` and the like) and imports an existing
Window Maker setup from `~/GNUstep` on its first start: themes, styles,
menus, the Dock and Clip, workspaces, key bindings and window attributes.
X programs run through Xwayland.

The program is `waystep`, and `waystepctl` controls a running session.

It is written in Zig on wlroots 0.20 and is free software under the GNU
General Public License, version 2 or later, like Window Maker. See
`COPYING` and `LICENSING.md`.

## Building

You need:

- Zig 0.17.1
- wlroots 0.20 (headers and library)
- wayland-server and `wayland-scanner`, xkbcommon, pixman, libdrm,
  FreeType, fontconfig, libpng, libjpeg (or libjpeg-turbo), libxcb and
  xcb-util-wm (`xcb-icccm`), found with pkg-config
- `sed` and `sh`, which the build uses to fill in installed paths

At run time, Xwayland is optional (for X programs), and a seat manager is
needed to run on a console (see below).

On Arch Linux, for example, with Zig 0.17.1 from
[ziglang.org](https://ziglang.org/download/):

```sh
pacman -S wlroots0.20 wayland xorg-xwayland libxkbcommon pixman libdrm \
    freetype2 fontconfig libpng libjpeg-turbo libxcb xcb-util-wm pkgconf
```

Build and install:

```sh
zig build -Doptimize=ReleaseSafe -Dwlroots-prefix=/usr --prefix /usr/local install
```

- `--prefix` sets where everything goes; without it, `zig-out` in the
  source tree. `DESTDIR` works for packaging.
- `-Dwlroots-prefix` is the prefix holding `include/wlroots-0.20` and
  `lib/libwlroots-0.20.so`. It defaults to `deps/prefix` in the source
  tree, for a private wlroots build.
- `-Ddatadir` and `-Dsysconfdir` change `share` and `etc` under the
  prefix.

`zig build install` puts these under the prefix:

| Path | What |
| --- | --- |
| `bin/waystep`, `bin/waystepctl` | The compositor and its control program |
| `share/waystep/` | WayStep's icons beside Window Maker's, Window Maker's pixmaps, backgrounds, styles, themes, icon set and menus, and the `autostart.sh` and `exitscript.sh` templates |
| `etc/waystep/` | Window Maker's global defaults: WindowMaker, WMWindowAttributes, WMState, WMRootMenu and WMGLOBAL |
| `share/wayland-sessions/waystep.desktop` | The login screen entry |

WayStep finds these through paths compiled in at build time, the way
Window Maker uses PKGDATADIR and its global defaults directory, so the
installed program does not need the source tree.

`zig build test` runs the unit tests. Some tests compare fonts and text
with results recorded on the maintainer's machine and are skipped where
those fonts are not installed.

## Running

Check the version:

```sh
waystep --version
```

### Nested, inside another session

Run `waystep` from a terminal in a Wayland session (sway, GNOME, KDE, or
another WayStep). wlroots opens a window on the parent session and
WayStep runs inside it. Inside an X11 session, this works when your
wlroots was built with its X11 backend.

`waystep --headless 1024x768` runs with no display at all, for scripts
and tests; `--capture FILE` saves the screen as a PNG and exits.
`--headless 1024x768,800x600@2` makes two outputs side by side, the second
at scale 2; `waystepctl output N scale S` changes a scale later.

### As a session

On a text console, log in and run `waystep`, or pick WayStep on a display
manager's login screen. Running from a console needs a seat manager
(systemd-logind, elogind or seatd) and `XDG_RUNTIME_DIR`.
[docs/session.md](docs/session.md) covers the setup, starting panels and
lockers with `-s`, switching consoles, and the Wayland protocols WayStep
supports for panels, lockers, idle daemons and display layout tools.

On the first start, WayStep copies an existing `~/GNUstep` into its XDG
directories, or else sets them up from the installed defaults, as Window
Maker's `wmaker.inst` does. [docs/session.md](docs/session.md#files-waystep-uses)
lists where each file goes. `waystep --help` lists the options.

## Names kept from Window Maker

WayStep keeps Window Maker's names wherever your files or other programs
depend on them, so your Window Maker files carry over:

- The defaults domains WindowMaker, WMWindowAttributes, WMState,
  WMRootMenu and WMGLOBAL, with their names and property list format, in
  `~/.config/waystep` (WMState in `~/.local/state/waystep`).
- The library's directory names: Icons, Pixmaps, Backgrounds, Themes,
  Styles and IconSets in `~/.local/share/waystep`, CachedPixmaps in
  `~/.cache/waystep`, and the `autostart` and `exitscript` scripts and
  menu files in `~/.config/waystep`.
- `~/GNUstep` itself, and `WMAKER_USER_ROOT` or `GNUSTEP_USER_ROOT` that
  move it, which the first start imports from.
- The first-start setup, which does what `wmaker.inst --batch` does.
- The `_WINDOWMAKER_XDNDEXCHANGE` X atom that dockapps use for drag and
  drop.

## Known differences from Window Maker

- WayStep keeps its files in the XDG directories, not `~/GNUstep`.
  Window Maker's tools, such as WPrefs, wdwrite, setstyle and getstyle,
  still read and write `~/GNUstep`, which WayStep reads only on its first
  start; edit the files in `~/.config/waystep` instead.
- Window Maker's helper programs are not part of WayStep: WPrefs.app,
  wmsetbg, setstyle, wmagnify and the rest. WayStep reads the defaults
  WPrefs writes, and the menu entries that run these programs work when
  Window Maker's versions are installed (WPrefs and wmsetbg run under
  Xwayland). WayStep draws WorkspaceBack and WorkspaceSpecificBack itself,
  as wmsetbg would.
- WayStep has its own icons: its mark on the Dock and the panels, and
  redrawn Clip, drawer and default application icons, with 2x and 4x
  copies. Window Maker's icons are installed beside them, and
  WMWindowAttributes entries that name Window Maker's `.xpm` icons bring
  them back.
- X-only options (ColormapMode, ColormapSize, UseSaveUnders,
  DisableDithering) are accepted and ignored.
- The Info panel shows WayStep's version and facts about the Wayland
  session in place of Window Maker's X server lines; it and the Legal
  panel credit Window Maker and keep its copyright notice.
- Images: XPM, PNG, JPEG and PNM load; TIFF, GIF and WebP do not yet.
  The installed defaults name the XPM icons.
- Builtin cursors show the xcursor theme's cursor of the same X cursor
  font name (left_ptr, fleur and so on); a theme without one shows its
  default cursor.
- The window inspector's Browse... button opens the desktop's file
  chooser (xdg-desktop-portal, kdialog or zenity) instead of Window
  Maker's icon chooser.
- Not implemented yet: the icon window (WM_HINTS IconWindowHint) of an
  X client that is not a dockapp.
- Wayland clients' icons come from the xdg-toplevel-icon protocol or the
  icon their desktop entry names, as X clients' come from _NET_WM_ICON.
- Files dropped on a Dock or Clip tile (DropCommand) arrive by XDND from
  X clients only, and Xwayland follows the pointer only over X windows;
  Wayland drags are not accepted yet.
- WayStep adds what a Wayland session needs from its compositor: panels
  and wallpapers (layer shell), screen locking, idle notification, output
  configuration and the other protocols listed in
  [docs/session.md](docs/session.md).
- Each output is one Xinerama head, in the order the output layout lists
  them; the first is the primary head.
- Scaled outputs: the frames, menus, panels, icons, Dock and Clip are
  drawn at the highest output scale with the same logical layout, and text
  is drawn at device pixels. An icon looks for a bigger copy in a `128` or
  `256` directory next to its file, else it is smooth-scaled. Xwayland
  windows are not scaled, because wlroots 0.20 has no Xwayland scale.
