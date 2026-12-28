# WayStep

WayStep is a Wayland compositor with a NeXT-style desktop: framed
windows, a Dock and Clip, miniwindows, workspaces and a root menu. It
keeps its configuration in the XDG directories (`~/.config/waystep` and
the like). X programs run through Xwayland. Its code derives from Window
Maker 0.96.0, and on its first start it imports an existing Window Maker
setup from `~/GNUstep`: themes, styles, menus, the Dock and Clip,
workspaces, key bindings and window attributes.

The program is `waystep`, `waystepctl` controls a running session, and
`waystep-setstyle` and the other `waystep-` tools change its
configuration from the command line.

It is written in Zig on wlroots 0.20 and is free software under the GNU
General Public License, version 2 or later, like Window Maker. See
`COPYING` and `LICENSING.md`.

## Building

You need:

- Zig 0.17.1
- [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which
  `zig build` fetches at the version `build.zig.zon` pins: the widgets,
  text, raster images, defaults domains and themes WayStep and its
  programs share. To build against a checkout of it instead, run
  `zig build --fork=../wstk`
- wlroots 0.20 (headers and library)
- wayland-server and `wayland-scanner`, xkbcommon, pixman, libdrm,
  FreeType, fontconfig, libpng, libjpeg (or libjpeg-turbo), libtiff,
  libwebp, librsvg, libxcb, xcb-util-wm (`xcb-icccm`), libinput, libdbus
  and libpulse, found with pkg-config
- `sed` and `sh`, which the build uses to fill in installed paths

At run time, Xwayland is optional (for X programs), a seat manager is
needed to run on a console (see below), and fontconfig must find at least
one font: without any, WayStep stops at startup and says so.

On Arch Linux, for example, with Zig 0.17.1 from
[ziglang.org](https://ziglang.org/download/):

```sh
pacman -S wlroots0.20 wayland xorg-xwayland libxkbcommon pixman libdrm \
    freetype2 fontconfig libpng libjpeg-turbo libtiff libwebp librsvg \
    libxcb xcb-util-wm pkgconf
```

Build and install:

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

- `--prefix` sets where everything goes; without it, `zig-out` in the
  source tree. `DESTDIR` works for packaging.
- wlroots 0.20 is found with pkg-config. `-Dwlroots-prefix` uses a
  private wlroots build instead, with its `wlroots-0.20.pc` in `lib` or
  `lib64`, and links it with a RUNPATH. It defaults to `deps/prefix` in
  the source tree when that exists.
- `-Ddatadir` and `-Dsysconfdir` change `share` and `etc`, relative to the
  prefix. `-Dsysconfdir=../etc` with `--prefix /usr` installs the global
  defaults in `/etc/waystep`, and waystep looks for them there.
- `-Dleak-check` is for testing: the programs report any memory still
  allocated when they exit.

`zig build install` puts these under the prefix:

| Path | What |
| --- | --- |
| `bin/waystep`, `bin/waystepctl` | The compositor and its control program |
| `bin/waystep-setstyle` and the rest | The configuration tools (see [Configuration tools](#configuration-tools)) |
| `bin/waystep-default` | Runs your default terminal, browser, file manager or mail client (see [Default applications](#default-applications)) |
| `bin/waystep-volume`, `bin/waystep-brightness` | Change the volume and the screen's brightness and show the level; the media keys run them (see `docs/session.md`) |
| `share/waystep/` | WayStep's icons beside Window Maker's, Window Maker's pixmaps, backgrounds, styles, themes, icon set and menus, and the `autostart.sh` and `exitscript.sh` templates |
| `etc/waystep/` | The global defaults: Settings, WindowAttributes, State, RootMenu and Global |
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
at scale 2; `waystepctl output N scale S` changes a scale later, and
`waystepctl output add WxH` and `waystepctl output N remove` plug in and
unplug headless outputs.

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

### Checking direct scan-out

Run `waystepctl presentation` for all outputs, or `waystepctl presentation eDP-1`
for one output by name or index. Query it from another machine or log it
in the background: opening a terminal over the game can force composition.

- `path=direct` means WayStep handed the buffer to the backend without a
  composition pass. `direct=42/50` counts direct commits out of all buffer
  commits since the output appeared. A nested backend can still pass the
  buffer to another compositor.
- `path=composited` includes a reason. `multiple` means more than one scene
  entry needs drawing, `locked` means the output requires rendering and
  `rejected` means the backend refused the proposed state. For a tested
  buffer, check its size, explicit sync, DMA-BUF format and modifier.
- `feedback=scanout` means WayStep recommends the output's preferred formats
  to the candidate surface. It does not guarantee direct scan-out. WayStep
  waits for 30 candidate frames before switching from `default` and counts
  back down during composition. `unavailable` means the output lacks DMA-BUF
  feedback support. `failed` means WayStep couldn't offer scan-out formats.
- `fps` and `p99_ms` describe the output's last 120 presentation intervals,
  not the game's internal render time. A gap of one second resets the sample.

## Configuration tools

Window Maker's command-line tools write to `~/GNUstep`, which WayStep no
longer reads. WayStep has its own versions, which take the same options,
print the same output and write the same property lists byte for byte,
into WayStep's XDG directories:

| WayStep | Window Maker | What it does |
| --- | --- | --- |
| `waystep-setstyle` | `setstyle` | Loads a style file or a `.themed` theme pack into the Settings domain |
| `waystep-getstyle` | `getstyle` | Prints the current style, writes it to a file, or with `-p NAME` makes a theme pack in `~/.local/share/waystep/Themes/NAME.themed` with the images it uses |
| `waystep-seticons` | `seticons` | Loads an icon set into WindowAttributes |
| `waystep-geticonset` | `geticonset` | Prints the windows' icons as an icon set, or writes it to a file |
| `waystep-wdwrite` | `wdwrite` | Sets one key of a defaults domain |
| `waystep-wdread` | `wdread` | Prints one key of a defaults domain |
| `waystep-setbg` | `wmsetbg` | Sets the workspace background, or one workspace's with `-w` |

Each tool is `waystep-` and the Window Maker name, without the `wm` of
`wmsetbg`, so they install beside Window Maker's without clashing, and a
script or menu moves over by adding the prefix. They are separate
programs rather than `waystepctl` commands because they edit files and
work whether or not WayStep is running, while `waystepctl` talks to a
running session.

A running WayStep sees the files change and applies them at once, so
nothing needs to tell it to reconfigure. The installed menus' Appearance
entries (themes, styles, icon sets, backgrounds, saving a theme or icon
set) run these tools.

Where they differ from Window Maker's:

- WayStep only writes a domain once something in it changes, so a domain
  without a user file yet reads as the installed global one, which is
  what `wmaker.inst` would have copied into `~/GNUstep`.
- `waystep-setbg` only saves the background, as `wmsetbg -u` does;
  WayStep then draws it. It saves it without `-u` too, since there is no
  root window to paint for the rest of the session only. `-d`, `-m`,
  `-c`, `-X` and `-display` are accepted and do nothing; `-helper` is
  not supported.
- `waystep-getstyle` and `waystep-geticonset` write files anywhere;
  Window Maker 0.96's only write under `~/GNUstep/Defaults` and
  `~/GNUstep/Library` and silently do nothing elsewhere.
- `waystep-getstyle -p` expands `~` in image paths when it copies them
  into the pack, and warns about an image it cannot find instead of
  deleting the pack's images.
- Run WayStep once before the tools if you have a `~/GNUstep` to import:
  a tool that writes a domain makes `~/.config/waystep`, and the first
  start only imports `~/GNUstep` when that directory does not exist yet.

`scripts/wtools-scenario.sh` checks the tools against Window Maker's.

## Default applications

The installed menus' Terminal, Web Browser, File Manager, Mail To and
Navigate entries, the built-in menu and the default Dock tile run
`waystep-default`, which starts the application you chose the
freedesktop way instead of a fixed program:

| Command | Runs |
| --- | --- |
| `waystep-default terminal [-e] [COMMAND...]` | `xdg-terminal-exec` when it is installed, else the first installed terminal `xdg-terminals.list` names (read as `xdg-terminal-exec` reads it, with the entry's `X-TerminalArgExec` before a command), else `$TERMINAL`, else the first of foot, alacritty, kitty, gnome-terminal, konsole and xfce4-terminal on `PATH`, else xterm |
| `waystep-default browser [URL]` | The default application for `x-scheme-handler/https` (then `http`, then `text/html`) |
| `waystep-default files [DIRECTORY]` | The default application for `inode/directory` |
| `waystep-default mail [ADDRESS]` | The default application for `x-scheme-handler/mailto` |

The default applications come from the `mimeapps.list` files, read in
the order `xdg-mime` reads them: `~/.config`, then `$XDG_CONFIG_DIRS`,
then each `applications` data directory, with a
`DESKTOP-mimeapps.list` for each of `$XDG_CURRENT_DESKTOP` first. Set
them with `xdg-mime default firefox.desktop x-scheme-handler/https` or
your desktop's settings. When none is set, `waystep-default` runs
`xdg-open`. `-n` prints the command instead of running it, which shows
what an entry will start.

Applications menu entries with `Terminal=true` also open in this
terminal. Menus and Dock tiles you already have are not changed: one
that names `xterm` still runs xterm. To use the defaults in your own
menu, write `EXEC waystep-default terminal` and the like.
`scripts/defaults-scenario.sh` checks the entries in a headless session.

## Names kept from Window Maker

WayStep keeps Window Maker's names wherever your files or other programs
depend on them, so your Window Maker files carry over:

- The defaults domains' property list format. Their files are Settings,
  WindowAttributes, RootMenu and Global in `~/.config/waystep` and State
  in `~/.local/state/waystep`; WayStep and its tools also accept Window
  Maker's names for them (WindowMaker, WMWindowAttributes, WMRootMenu,
  WMGLOBAL and WMState) and rename files that still have them.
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

- WayStep keeps its files in the XDG directories, not `~/GNUstep`, and
  its configuration tools are `waystep-setstyle`, `waystep-getstyle`,
  `waystep-seticons`, `waystep-geticonset`, `waystep-wdwrite`,
  `waystep-wdread` and `waystep-setbg` (see
  [Configuration tools](#configuration-tools)). Window Maker's own tools
  still read and write `~/GNUstep`, which WayStep reads only on its first
  start, so they no longer change WayStep's setup.
- WPrefs.app, wmagnify, wmiv and the X clipboard tools (wxcopy,
  wxpaste) are not part of WayStep. WPrefs writes `~/GNUstep`, so its
  changes reach WayStep only through the first start's import. WayStep
  draws WorkspaceBack and WorkspaceSpecificBack itself, as wmsetbg would.
- WayStep has its own icons: its mark on the Dock and the panels, and
  redrawn Clip, drawer and default application icons, with 2x and 4x
  copies. Window Maker's icons are installed beside them, and
  WindowAttributes entries that name Window Maker's `.xpm` icons bring
  them back.
- X-only options (ColormapMode, ColormapSize, UseSaveUnders,
  DisableDithering) are accepted and ignored.
- The Info panel shows WayStep's version and facts about the Wayland
  session in place of Window Maker's X server lines; it and the Legal
  panel credit Window Maker and keep its copyright notice.
- Images: PNG, JPEG, TIFF, WebP, SVG, XPM and PNM load; GIF does not.
  SVG, which Window Maker does not read, is drawn at the size it is
  shown, so applications that ship only a scalable hicolor icon get it.
  The icon cache saves PNG files, not XPM.
- Builtin cursors show the xcursor theme's cursor of the same X cursor
  font name (left_ptr, fleur and so on); a theme without one shows its
  default cursor.
- The window inspector's Browse... button opens the desktop's file
  chooser (xdg-desktop-portal, kdialog or zenity) instead of Window
  Maker's icon chooser.
- A fullscreen window stays above the other windows only while it, or a
  dialog of it, has the focus, or while the focus is on another display,
  as in GNOME; a window without decorations that fills its display, as
  older games make, does the same. In Window Maker a fullscreen window
  stays on top when it loses the focus.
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
- Each monitor starts at a scale chosen from its size and resolution, as
  KDE Plasma chooses it; the `OutputScales` option sets it by output
  name. The pointer uses the cursor theme and size from `CursorTheme` and
  `CursorSize`, the environment or the desktop settings, and programs are
  told the same. See [docs/session.md](docs/session.md).
- Keyboard layouts, XKB options and key repeat, and the mouse and
  touchpad settings GNOME and KDE offer (speed, acceleration, natural
  scrolling, tap to click, scroll and click methods, left-handed buttons),
  come from new Settings options and apply to every device at once.
  See [docs/session.md](docs/session.md).
- A four-finger swipe up on a touchpad shows every window side by side
  to pick one from, as Mission Control does; a swipe down tiles the
  windows on the screen in a grid, and swiping down again puts them back.
  Programs get the other touchpad gestures.
- WayStep shows desktop notifications itself, in WINGs-style panels with
  icons and action buttons, blanks the screen when idle, and locks it with
  waystep-lock, its own locker (built separately), after blanking and
  before the computer sleeps. See
  [docs/session.md](docs/session.md).
- WayStep draws frames, menus, panels, icons, the Dock and the Clip at
  each display's scale. When a window spans displays, its frame uses the
  scale of the display that shows most of it. Dragging it across redraws
  the frame without changing its logical size. Text aligns to device
  pixels. An icon looks for a bigger copy in a `128` or
  `256` directory next to its file, else it is smooth-scaled. Xwayland
  windows are not scaled, because wlroots 0.20 has no Xwayland scale.
  Panel images enlarged from a scale 1 drawing can look soft at scale 2.
- When an output is unplugged or made smaller, the windows on it stay
  where they were, which can leave them off screen.
- On a MacBook whose boot loader shows the camera notch (Asahi's
  `show-notch`), windows keep out of the strip beside the notch, whose
  height the device tree gives, and the strip stays empty. An
  `OutputLayout` entry's `Notch = "WxH"` sets the notch's size in the
  display's pixels (the firmware gives no width; 400 is assumed), and
  `Notch = None` gives the strip back to windows. A layer-shell panel in
  the strip shares it.

[CHANGELOG.md](CHANGELOG.md) lists what each release changed and its known
gaps.
