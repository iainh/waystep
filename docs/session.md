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
- `Xwayland` on `PATH` for X11 programs. Without it WayStep logs
  "XWayland is not available" and runs Wayland clients only. Pass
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

## Files WayStep reads

WayStep looks for Window Maker's files where `zig build install` puts
them, the way wmaker uses its PKGDATADIR and GLOBAL_DEFAULTS_SUBDIR:

| Directory | Holds | Window Maker's |
| --- | --- | --- |
| `<prefix>/share/waystep` | Icons, Pixmaps, Backgrounds, Styles, Themes, IconSets, menus, `autostart.sh`, `exitscript.sh` | `/usr/share/WindowMaker` |
| `<prefix>/etc/waystep` | Global defaults: WindowMaker, WMWindowAttributes, WMState, WMRootMenu, WMGLOBAL | `/etc/WindowMaker` |
| `~/GNUstep` | Your defaults and library, as with Window Maker | `~/GNUstep` |

`-Ddatadir` and `-Dsysconfdir` change `share` and `etc`, relative to the
prefix. `waystep --global_defaults_path` prints the global defaults
directory. On its first start, when `~/GNUstep/Defaults/WindowMaker` is
missing, WayStep does what `wmaker.inst --batch` does and sets up
`~/GNUstep` from these files. An existing `~/GNUstep` from Window Maker
works as it is; both read the same files there.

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

## Checking a setup

`scripts/protocols-test.sh` runs these protocols against a headless
WayStep with `tools/wlproto` (build it with `make -C tools`). It does not
cover the DRM session, VT switching, cursor-shape, pointer constraints or
virtual keyboards, which need real hardware or a client that the tests do
not have yet.
