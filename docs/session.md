# Running WayStep as a session

WayStep runs on a text console through DRM/KMS for the screens and libinput
for the keyboard and mouse, the same way other wlroots compositors do. It
needs a seat manager to open those devices without root, a runtime
directory, and a few session programs for the jobs Window Maker leaves to
others.

## What WayStep needs from the system

wlroots picks the backend itself (`wlr_backend_autocreate`). On a console
with no `WAYLAND_DISPLAY` or `DISPLAY` set, it opens a session through
libseat and uses the DRM and libinput backends.

- A seat manager: systemd-logind, elogind or seatd. With seatd, run
  `seatd` as a service and add your user to its group (often `seat` or
  `video`). With logind nothing extra is needed for the active console.
- `XDG_RUNTIME_DIR` set to a directory only you can use. logind sets it;
  with seatd, `pam_rundir` or a line in your shell profile can.
- A GPU with a DRM driver. Set `WLR_RENDERER=pixman` for software
  rendering if GL fails, and `WLR_DRM_DEVICES=/dev/dri/card1` to pick a
  card.
- `Xwayland` on `PATH` for X11 programs. When it is missing or fails to
  start, WayStep logs "XWayland did not become ready" after three seconds,
  runs the `-s` commands and carries on with Wayland clients only. Pass
  `--no-xwayland` to skip it on purpose.

WayStep writes its control socket to
`$XDG_RUNTIME_DIR/waystep-$WAYLAND_DISPLAY.sock` and exports
`WAYLAND_DISPLAY`, `DISPLAY` (once Xwayland is up) and `WAYSTEP_SOCKET` to
the programs it starts.

## Starting it

From a console, log in and run:

```sh
waystep -s 'exec waybar' -s 'exec swayidle -w timeout 600 swaylock'
```

Each `-s COMMAND` runs through `sh -c` once the compositor is ready, and
after Xwayland is up, so X programs can be among them. Children are
reaped as they exit.

A display manager such as GDM, SDDM or greetd can start WayStep from its
session file. `zig build install` puts it in
`<prefix>/share/wayland-sessions/waystep.desktop`:

```ini
[Desktop Entry]
Name=WayStep
Comment=A Wayland compositor based on Window Maker
Exec=waystep
TryExec=waystep
Type=Application
DesktopNames=waystep
```

Display managers look in `/usr/share/wayland-sessions` and, for most of
them, the other `wayland-sessions` directories on `XDG_DATA_DIRS`. With a
prefix other than `/usr`, such as `/usr/local`, link or copy the file
into `/usr/share/wayland-sessions` if WayStep does not appear on the
login screen.
`Exec=waystep` is found on the display manager's `PATH`; give the full
path there if `<prefix>/bin` is not on it.

## Files WayStep uses

Your files follow the XDG Base Directory Specification. Each variable
falls back to the directory shown when it is unset, empty or not an
absolute path:

| Directory | Holds | Window Maker's |
| --- | --- | --- |
| `$XDG_CONFIG_HOME/waystep` (`~/.config/waystep`) | The defaults domains WindowMaker, WMWindowAttributes, WMRootMenu and WMGLOBAL, menu files, `autostart`, `exitscript` | `~/GNUstep/Defaults`, `~/GNUstep/Library/WindowMaker` |
| `$XDG_STATE_HOME/waystep` (`~/.local/state/waystep`) | The saved session, WMState, and the Run dialog's history | `~/GNUstep/Defaults/WMState`, `~/GNUstep/.AppInfo/WindowMaker` |
| `$XDG_CACHE_HOME/waystep` (`~/.cache/waystep`) | `CachedPixmaps`, the icons of docked applications | `~/GNUstep/Library/WindowMaker/CachedPixmaps` |
| `$XDG_DATA_HOME/waystep` (`~/.local/share/waystep`) | Your Icons, Pixmaps, Backgrounds, Themes, Styles and IconSets | `~/GNUstep/Library/Icons`, `~/GNUstep/Library/WindowMaker` |

The domain files keep Window Maker's names and property list format, so
you can edit them, by hand or with `waystep-setstyle`, `waystep-wdwrite`
and the other tools in the [README](../README.md#configuration-tools), and
WayStep reloads WindowMaker and WMWindowAttributes when they change.
Icons and pixmaps are looked for in the data and cache directories, then
on IconPath or PixmapPath, then in `waystep/Icons`,
`waystep/Pixmaps` or `waystep/Backgrounds` under each directory of
`$XDG_DATA_DIRS` (`/usr/local/share:/usr/share`). In OPEN_MENU paths,
`#userdatadir#` names `$XDG_DATA_HOME/waystep`.

The installed files are where `zig build install` puts them, the way
wmaker uses its PKGDATADIR and GLOBAL_DEFAULTS_SUBDIR:

| Directory | Holds | Window Maker's |
| --- | --- | --- |
| `<prefix>/share/waystep` | Icons, Pixmaps, Backgrounds, Styles, Themes, IconSets, menus, `autostart.sh`, `exitscript.sh` | `/usr/share/WindowMaker` |
| `<prefix>/etc/waystep` | Global defaults: WindowMaker, WMWindowAttributes, WMState, WMRootMenu, WMGLOBAL | `/etc/WindowMaker` |

A global defaults file in `waystep/` under a directory of
`$XDG_CONFIG_DIRS` (`/etc/xdg`) is read in place of the one in
`<prefix>/etc/waystep`. `-Ddatadir` and `-Dsysconfdir` change `share` and
`etc`, relative to the prefix. `waystep --global_defaults_path` prints the
installed global defaults directory.

### The first start

When `$XDG_CONFIG_HOME/waystep` does not exist and `~/GNUstep` (or
`$WMAKER_USER_ROOT` or `$GNUSTEP_USER_ROOT`) holds Window Maker's files,
WayStep copies them to the directories above and logs each one. Paths
inside the copied files that point into `~/GNUstep`, such as IconPath,
PixmapPath, WMWindowAttributes Icon entries, OPEN_MENU paths and theme
backgrounds, are changed to the new places. Other programs' domains,
`WPrefs` and the README files are not copied. WayStep only reads
`~/GNUstep`; it never changes it, and does not read it again once
`~/.config/waystep` exists. To import again, move `~/.config/waystep`
aside and restart.

Then, when there is no WindowMaker domain, WayStep does what
`wmaker.inst --batch` does: it creates the directories and copies the
installed WindowMaker domain, `autostart.sh` and `exitscript.sh` into
`~/.config/waystep`.

## Switching consoles

Ctrl+Alt+F1 to Ctrl+Alt+F12 switch virtual terminals. The default XKB
keymap turns them into the `XF86Switch_VT_1` to `XF86Switch_VT_12`
keysyms, and WayStep asks the session to change VT when it sees one. These
keys work even while the screen is locked. Under a nested or headless
backend there is no session and they pass to clients like other keys.

## Session programs

Window Maker leaves panels, screen locking and idle handling to other
programs. WayStep supports the Wayland protocols those programs use:

| Job | Protocol | Example programs |
| --- | --- | --- |
| Panels, docks, wallpapers, notifications | wlr-layer-shell | waybar, swaybg, mako |
| Taskbars | wlr-foreign-toplevel-management | waybar's taskbar, sfwbar |
| Screen locking | ext-session-lock-v1 | swaylock, gtklock |
| Idle actions | ext-idle-notify-v1, idle-inhibit | swayidle; video players inhibit |
| Display layout | wlr-output-management | wlr-randr, kanshi, wdisplays |
| Focus requests | xdg-activation | launchers, notifications |
| Remote and scripted input | virtual keyboard and pointer | wtype, wayvnc |
| Games and 3D programs | pointer constraints, relative pointer | most SDL programs |
| Pointer shapes | cursor-shape | GTK 4, Qt 6 |
| Input methods | text-input-v3, input-method-v2 | IBus, fcitx5; GTK, Qt and foot as applications |
| The bell | xdg-system-bell-v1 | foot, GTK 4, Qt 6 |

Layer-shell surfaces sit on Window Maker's stacking levels: background
surfaces on the desktop level, bottom surfaces on the sunken level, top
surfaces on the Dock level, and overlay surfaces on the screen-saver
level. A panel's exclusive zone shrinks the usable area, so window
placement and maximize keep clear of it, and X programs see the same area
as `_NET_WORKAREA`.

The session lock covers every screen with black until the locker draws,
and sends all keys to the locker. If the locker crashes the screen stays
locked; start it again (for example from another console with
`WAYLAND_DISPLAY=wayland-0 swaylock`) to unlock.

### Input methods

An input method such as IBus or fcitx5 connects with input-method-v2 and
serves the window with the keyboard, if that window uses text-input-v3.
While the window's text field is active, the input method grabs the
keyboard: the keys Window Maker binds, its menus and panels still come
first, and the rest go to the input method instead of the window. The
input method's preedit, committed text and deletions reach the window,
and the window's surrounding text, content type and text cursor reach the
input method. Its candidate list opens below the text cursor, or above it
when there is no room below, and is kept on the cursor's screen. One input
method runs at a time; a second is told it is unavailable.

Start the input method in the session, for example
`waystep -s 'exec fcitx5 -d'` or `-s 'exec ibus-daemon -drx'`. X programs
reach it through the input method's own X support (XIM), not these
protocols.

### The bell

Programs ring the bell with xdg-system-bell-v1. The WindowMaker domain's
`BellMode` option says what a ring does:

| BellMode | A ring |
| --- | --- |
| `Visual` (the default) | Flashes the title bar of the window that rang, or of the focused window when the ring names none, for 150 ms. With no such window, or one without a title bar, the whole screen flashes. |
| `Sound` | Plays the sound theme's `bell` with `canberra-gtk-play`, which must be installed. |
| `None` | Nothing. |

Set it with `waystep-wdwrite WindowMaker BellMode Sound`; a running
WayStep applies it at once. Xwayland 24.1 does not pass X programs' bells
on and wlroots 0.20 does not report them, so X programs' bells are not
heard or seen; an Xwayland built with xdg-system-bell support sends them
through the protocol like any other program's.

## Checking a setup

`scripts/protocols-test.sh` runs these protocols against a headless
WayStep with `tools/wlproto` (build it with `make -C tools`), and
`scripts/ime-bell-test.sh` runs the input method and bell protocols with
`tools/wlime`. It does not
cover the DRM session, VT switching, cursor-shape, pointer constraints or
virtual keyboards, which need real hardware or a client that the tests do
not have yet.

`scripts/robustness-test.sh PREFIX` runs a headless WayStep through broken
and missing configuration, a missing install, Xwayland failing to start,
clients killed in the middle of a move or resize, and outputs unplugged
while in use. Give it a build made with `-Dleak-check`, so that memory
left allocated at exit fails it too.
[release-checklist.md](release-checklist.md) lists the checks that need
real hardware.
