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
Comment=A Wayland compositor with a NeXT-style desktop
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

### Desktop portals and D-Bus services

When it runs on real hardware, WayStep passes `WAYLAND_DISPLAY`,
`DISPLAY`, `XDG_CURRENT_DESKTOP`, `XDG_SESSION_TYPE`, `XCURSOR_THEME` and
`XCURSOR_SIZE` to D-Bus and the systemd user manager with
`dbus-update-activation-environment --systemd`, before it runs the startup
programs. Services they start on demand, such as xdg-desktop-portal, then
reach the session. Without this, GTK programs wait up to two minutes at
startup for a portal that cannot start.

`zig build install` also puts `waystep-portals.conf` in
`<prefix>/share/xdg-desktop-portal`. It picks the GTK portal backend,
gnome-keyring for secrets and xdg-desktop-portal-wlr for screenshots and
screen sharing. Copy it to `~/.config/xdg-desktop-portal/` and edit it to
choose others. With a prefix whose `share` is not on `XDG_DATA_DIRS`,
copy it to `/usr/share/xdg-desktop-portal` instead.

### Authentication prompts

Programs that need polkit's authorization, such as mounting a disk,
changing a network connection, enrolling a fingerprint or `pkexec`, need
an authentication agent in the session to ask for the password. Without
one they fail with "Not Authorized" or "Request dismissed". WayStep does
not include one: `waystep-polkit-agent`, built from its own source tree,
is WayStep's, and installs a user unit that `waystep-session.target`
starts once it is enabled:

```sh
systemctl --user enable waystep-polkit-agent.service
```

Another desktop's agent, such as polkit-gnome or lxqt-policykit, works
too; start it from the `autostart` script. polkit allows one agent per
session.

### Programs that open at login

`waystep-session.target` pulls in systemd's `xdg-desktop-autostart.target`,
so the freedesktop autostart entries open with the session, as they do in
GNOME and KDE Plasma: the desktop files in `~/.config/autostart` and in
`autostart` under each directory of `$XDG_CONFIG_DIRS` (`/etc/xdg`), a
user's file hiding a system one of the same name.
`systemd-xdg-autostart-generator` turns each into a unit, skipping those
with `Hidden=true`, whose `OnlyShowIn` leaves out `waystep` or whose
`NotShowIn` names it, and those whose program is not installed. It does
not read GNOME's `X-GNOME-Autostart-enabled`, so an entry GNOME shows as
off still opens here. The units log to the journal and stop when the
session ends.

The WayStep Control Centre's Login Items page lists these entries and
turns them on and off, and lists the user services the session target
starts, such as `waystep-tray`. Window Maker's own ways of starting
programs still work beside them: the `autostart` script, the `-s`
commands, the Dock's AutoLaunch and the saved session.

## Files WayStep uses

Your files follow the XDG Base Directory Specification. Each variable
falls back to the directory shown when it is unset, empty or not an
absolute path:

| Directory | Holds | Window Maker's |
| --- | --- | --- |
| `$XDG_CONFIG_HOME/waystep` (`~/.config/waystep`) | The defaults domains Settings, WindowAttributes, RootMenu and Global, menu files, `autostart`, `exitscript` | `~/GNUstep/Defaults`, `~/GNUstep/Library/WindowMaker` |
| `$XDG_STATE_HOME/waystep` (`~/.local/state/waystep`) | The saved session, State, and the Run dialog's history | `~/GNUstep/Defaults/WMState`, `~/GNUstep/.AppInfo/WindowMaker` |
| `$XDG_CACHE_HOME/waystep` (`~/.cache/waystep`) | `CachedPixmaps`, the icons of docked applications, saved as PNG (Window Maker saves XPM) | `~/GNUstep/Library/WindowMaker/CachedPixmaps` |
| `$XDG_DATA_HOME/waystep` (`~/.local/share/waystep`) | Your Icons, Pixmaps, Backgrounds, Themes, Styles and IconSets | `~/GNUstep/Library/Icons`, `~/GNUstep/Library/WindowMaker` |

The domain files keep Window Maker's property list format, so you can
edit them, by hand or with `waystep-setstyle`, `waystep-wdwrite` and the
other tools in the [README](../README.md#configuration-tools), and
WayStep reloads Settings and WindowAttributes when they change. Window
Maker named them WindowMaker, WMWindowAttributes, WMRootMenu, WMGLOBAL
and WMState: the tools accept those names too, and WayStep and its tools
rename files with the old names when they start, unless a file with the
new name is already there.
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
| `<prefix>/etc/waystep` | Global defaults: Settings, WindowAttributes, State, RootMenu, Global | `/etc/WindowMaker` |

A global defaults file in `waystep/` under a directory of
`$XDG_CONFIG_DIRS` (`/etc/xdg`) is read in place of the one in
`<prefix>/etc/waystep`. `-Ddatadir` and `-Dsysconfdir` change `share` and
`etc`, relative to the prefix. `waystep --global_defaults_path` prints the
installed global defaults directory.

### The first start

When `$XDG_CONFIG_HOME/waystep` does not exist and `~/GNUstep` (or
`$WMAKER_USER_ROOT` or `$GNUSTEP_USER_ROOT`) holds Window Maker's files,
WayStep copies them to the directories above, with the domains under
their new names, and logs each one. Paths inside the copied files that
point into `~/GNUstep`, such as IconPath, PixmapPath, WMWindowAttributes
Icon entries, OPEN_MENU paths and theme backgrounds, are changed to the
new places. Other programs' domains, `WPrefs` and the README files are
not copied. WayStep only reads
`~/GNUstep`; it never changes it, and does not read it again once
`~/.config/waystep` exists. To import again, move `~/.config/waystep`
aside and restart.

Then, when there is no Settings domain, WayStep does what
`wmaker.inst --batch` does: it creates the directories and copies the
installed Settings domain, `autostart.sh` and `exitscript.sh` into
`~/.config/waystep`.

## Switching consoles

Ctrl+Alt+F1 to Ctrl+Alt+F12 switch virtual terminals. The default XKB
keymap turns them into the `XF86Switch_VT_1` to `XF86Switch_VT_12`
keysyms, and WayStep asks the session to change VT when it sees one. These
keys work even while the screen is locked. Under a nested or headless
backend there is no session and they pass to clients like other keys.

## Session programs

Window Maker leaves panels, screen locking and idle handling to other
programs. WayStep shows notifications itself, blanks the screen and runs a
screen locker (see [Notifications](#notifications) and
[Blanking and locking](#blanking-and-locking)), and supports the Wayland
protocols other programs use:

| Job | Protocol | Example programs |
| --- | --- | --- |
| Panels, docks, wallpapers, other notification servers | wlr-layer-shell | waybar, swaybg, mako |
| Taskbars | wlr-foreign-toplevel-management | waybar's taskbar, sfwbar |
| Screen locking | ext-session-lock-v1 | waystep-lock, swaylock, gtklock |
| Idle actions | ext-idle-notify-v1, idle-inhibit | swayidle; video players inhibit |
| Display layout | wlr-output-management | wlr-randr, kanshi, wdisplays |
| Turning displays off | wlr-output-power-management | swayidle with wlopm |
| Night light | wlr-gamma-control | wlsunset, gammastep |
| Remote desktops and virtual machines | keyboard-shortcuts-inhibit | Remmina, virt-manager, GNOME Boxes |
| Dialogs for another program's window | xdg-foreign (v1 and v2) | desktop portals' file choosers |
| Modal dialogs | xdg-dialog-v1 | GTK 4 |
| Focus requests | xdg-activation | launchers, notifications |
| Remote and scripted input | virtual keyboard and pointer | wtype, wayvnc |
| Games and 3D programs | pointer constraints (held only while the program has the keyboard focus), relative pointer | most SDL programs |
| GPU synchronization, where the GPU driver supports it | linux-drm-syncobj-v1 (explicit sync) | Xwayland, Vulkan programs; needed by NVIDIA's driver |
| Lower latency in fullscreen games | tearing-control-v1 | Xwayland, Vulkan programs with vsync off |
| Pointer shapes | cursor-shape | GTK 4, Qt 6 |
| Touchpad pinch, swipe and hold (not four-finger swipes) | pointer-gestures | Firefox, GTK 4, Evince |
| Input methods | text-input-v3, input-method-v2 | IBus, fcitx5; GTK, Qt and foot as applications |
| The bell | xdg-system-bell-v1 | foot, GTK 4, Qt 6 |
| Programs on Dock tiles | waystep-dock-v1 (WayStep's own) | waystep-tray |

Layer-shell surfaces sit on Window Maker's stacking levels: background
surfaces on the desktop level, bottom surfaces on the sunken level, top
surfaces on the Dock level, and overlay surfaces on the screen-saver
level. A panel's exclusive zone shrinks the usable area, so window
placement and maximize keep clear of it, and X programs see the same area
as `_NET_WORKAREA`.

An overlay that asks for the keyboard exclusively, as
waystep-polkit-agent's prompt does, has it until it closes, whatever
window has the focus. Opening one closes the overview, the workspace pager
and a program's open menu, and WayStep's own menus and panels take no keys
meanwhile. WayStep's key bindings still work.

A program using waystep-dock-v1 (`protocol/waystep-dock-v1.xml` in
wstk, which generates its client code) lives on
tiles in the Dock instead of in a window, as a dockapp does. It takes the
first free Dock slot, and as many free slots below it as it asks for. Move
it by dragging with the modifier held, as you move a dockapp; the Dock
remembers its slot by the program's app_id, and it goes back there when
it starts again. In a drawer, the Clip or the icon yard it gets one tile.

A display that a program turns off stays off through input and blanking
until a program turns it back on. Night-light programs need a display
with gamma ramps, which DRM outputs have and nested or headless ones do
not.

While a window that inhibits shortcuts has the focus, WayStep's key
bindings and root menu shortcuts go to it instead, so a remote desktop or
virtual machine gets Alt+Tab and the like. The volume, brightness and
console switching keys still work, and focusing another window with the
mouse gives the bindings back.

A window with a modal dialog open passes the focus on to the dialog: a
click on the window or its taskbar entry focuses the dialog. Through
xdg-foreign, a portal's dialog becomes a transient of the program's
window that opened it, as it would in that program.

The session lock covers every screen with black until the locker draws,
and sends all keys to the locker. If the locker crashes the screen stays
locked; start it again (for example from another console with
`WAYLAND_DISPLAY=wayland-0 waystep-lock`) to unlock.

`waystep --locked` starts with the screen locked in the same way, black
until a locker locks and draws. A display manager runs its login screen
like that, so nothing else on the screen can be seen or used before the
login screen covers it, or after it crashes. Lockers and login screens can
fade their surfaces with alpha-modifier (`wp_alpha_modifier_v1`).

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

Programs ring the bell with xdg-system-bell-v1. The Settings domain's
`BellMode` option says what a ring does:

| BellMode | A ring |
| --- | --- |
| `Visual` (the default) | Flashes the title bar of the window that rang, or of the focused window when the ring names none, for 150 ms. With no such window, or one without a title bar, the whole screen flashes. |
| `Sound` | Plays the sound theme's `bell` with `canberra-gtk-play`, which must be installed. |
| `None` | Nothing. |

Set it with `waystep-wdwrite Settings BellMode Sound`; a running
WayStep applies it at once. Xwayland 24.1 does not pass X programs' bells
on and wlroots 0.20 does not report them, so X programs' bells are not
heard or seen; an Xwayland built with xdg-system-bell support sends them
through the protocol like any other program's.

### Linear XR24 buffers for a game

If a game chooses a tiled buffer that the display cannot scan out, try
`LinearXR24` in `WindowAttributes`. For example, if `RDR2.exe` has no
existing entry, run:

```sh
waystep-wdwrite WindowAttributes RDR2.exe '{ LinearXR24 = YES; }'
```

If the entry already exists, add `LinearXR24 = YES;` to it to keep its
other settings. Restart the game. WayStep matches the Wayland client's
Linux process name (`/proc/PID/comm`, up to 15 bytes), because the game
can allocate buffers before it sets a window ID. The `*` rule doesn't apply.

For each new matching surface, WayStep advertises only the linear layout
for XRGB8888 if the renderer can import it. Other formats stay available.
The hint lasts for the surface's lifetime, even outside fullscreen. It
doesn't force direct scan-out. Set `LinearXR24` to `NO` and restart the
game to restore normal feedback.

### Output scales

Each monitor starts at the scale KDE Plasma would choose for it, from the
physical size its EDID reports and its preferred mode. A monitor aims at
96 dpi, a built-in laptop panel (eDP, LVDS or DSI) at 125 dpi and a
screen over 50 cm tall, a TV, at 30.5 dpi. The scale is rounded to a
multiple of 0.05, kept between 1 and 3, and low enough to leave at least
800 logical pixels each way. A scale under 1.2 becomes 1, and one within
0.06 of a whole number becomes that number. For example:

| Screen | Scale |
| --- | --- |
| 27" 3840x2160 monitor | 1.7 |
| 14" 2880x1800 laptop panel | 2 |
| 27" 2560x1440 monitor | 1 |
| 24" 1920x1080 monitor | 1 |
| 65" 3840x2160 TV | 2.25 |

A monitor whose EDID gives no size, a side under 3 mm, its aspect ratio
as the size (16x9, 160x90 and the like, which projectors report), or a
size that works out above 600 dpi starts at scale 1. The log names each
monitor's size and the scale chosen.

The Settings domain's `OutputScales` option sets a monitor's scale by
its output name, as `wlr-randr` lists it; `Auto` or no entry keeps the
automatic choice:

```sh
waystep-wdwrite Settings OutputScales '{ "DP-1" = 1.5; "eDP-1" = 2; }'
```

A running WayStep applies a change at once. Scales set through output
management (`wlr-randr --scale`, kanshi, wdisplays) apply too and last
for the session, also when a monitor is unplugged and plugged back in;
WayStep does not write them to `OutputScales`, so a tool such as kanshi
stays in charge of its own profiles. Changing `OutputScales` replaces a
scale set that way for the monitors whose entry changed.

### Output layout

The `OutputLayout` option keeps what each monitor is set to when it is
plugged in: its mode, its position on the desktop, its scale, and whether
it is used. The WayStep Control Centre writes it when you keep a change on
its Displays page; you can also write it by hand:

```sh
waystep-wdwrite Settings OutputLayout '{
  "Dell Inc.|DELL U2720Q|5KC0J33" = { Mode = "3840x2160@60"; Position = "0,0"; Scale = 1.5; };
  "eDP-1" = { Enabled = NO; };
}'
```

Each entry is named `make|model|serial`, as the monitor's EDID reports
them, so it follows the monitor to another port or dock; a monitor
without a serial number goes by its output name, and an entry under the
output name also applies to whatever monitor is plugged in there. Every
setting is optional:

| Setting | Value | Without it |
| --- | --- | --- |
| `Mode` | `WxH` or `WxH@HZ`; the closest rate of that size is used | The preferred mode, also when the monitor has no mode of that size |
| `Position` | `X,Y` in logical pixels | Right of the monitors already placed |
| `Scale` | A number from 0.25 to 8, or `Auto` | `OutputScales`, then the automatic scale |
| `Enabled` | `YES` or `NO` | `YES`; the last monitor in use is never turned off |
| `AdaptiveSync` | `Off`, `Fullscreen` or `Always`: when a monitor that supports a variable refresh rate (FreeSync, G-Sync, VRR) uses it | `Fullscreen`: while a fullscreen window shows on the monitor |
| `AllowTearing` | `YES` or `NO`: whether a fullscreen program that asks for it (tearing-control-v1) may show frames without waiting for the monitor's refresh | `YES` |

A variable refresh rate lets a game's frames reach the screen as soon as
they are drawn, without stutter when it runs below the monitor's rate.
`Fullscreen` keeps it off on the desktop, where some monitors flicker
with it. Tearing trades a torn line on the screen for lower latency; only
programs that ask for it get it, usually when a game's vsync is off. The
log notes whether each monitor supports a variable refresh rate, and
when WayStep turns it on or off.

A running WayStep applies a change at once. Output management tools
change the layout for the session without writing `OutputLayout`, as they
do for scales.

### The cursor

The pointer uses the xcursor theme and size from the first of these that
sets them: the Settings domain's `CursorTheme` and `CursorSize`
options, `XCURSOR_THEME` and `XCURSOR_SIZE` in WayStep's environment, the
GNOME interface settings `cursor-theme` and `cursor-size` (which GTK
reads and Plasma keeps in step, read with `dconf`), and the theme
`~/.icons/default/index.theme` inherits (also looked for in
`~/.local/share/icons` and `/usr/share/icons`). Without any of them it is
the `default` theme at 24 pixels.

```sh
waystep-wdwrite Settings CursorTheme Adwaita
waystep-wdwrite Settings CursorSize 32
```

The size is in logical pixels: each monitor shows the theme's image for
its scale, so the cursor is sharp at scale 2. WayStep sets
`XCURSOR_THEME` and `XCURSOR_SIZE` for the programs it starts and for
Xwayland, and pointer shapes that programs ask for with cursor-shape come
from the same theme. A running WayStep shows a new theme at once;
programs already running keep the cursor they loaded.

### Keyboards, mice and touchpads

Every keyboard, including ones plugged in later, gets its keymap and key
repeat from the Settings domain. Every mouse and touchpad gets the
libinput settings below; a setting a device does not support is left
alone on it. A running WayStep applies a change at once. The WayStep
Control Centre's Keyboard and Mouse & Touchpad pages write these options.

| Option | Value | Default |
| --- | --- | --- |
| `KeyboardLayouts` | Up to four XKB layouts, a variant in brackets: `(us, "us(dvorak)")` | `()`: `XKB_DEFAULT_LAYOUT`, else `us` |
| `KeyboardModel` | An XKB model such as `pc105` | `""`: `XKB_DEFAULT_MODEL` or XKB's |
| `KeyboardOptions` | XKB options: `("grp:alt_shift_toggle", "ctrl:nocaps")` | `()`: `XKB_DEFAULT_OPTIONS` |
| `KeyRepeat` | `YES` or `NO` | `YES` |
| `KeyRepeatDelay` | Milliseconds before a held key repeats, 100 to 2000 | `600` |
| `KeyRepeatRate` | Repeats a second, 1 to 100 | `25` |
| `NumLock` | `On`, `Off` or `Unchanged`: Num Lock when WayStep starts, a keyboard is plugged in or the keymap changes | `Unchanged` |
| `LeftHanded` | `YES` swaps the primary and secondary buttons | `NO` |
| `MouseSpeed`, `TouchpadSpeed` | -100 (slow) to 100 (fast) | `0` |
| `MouseAcceleration`, `TouchpadAcceleration` | `Adaptive` or `Flat` | `Adaptive` |
| `MouseScrollSpeed`, `TouchpadScrollSpeed` | How far a scroll goes, in percent, 10 to 1000 | `100` |
| `MouseNaturalScroll`, `TouchpadNaturalScroll` | `YES` scrolls the content with the fingers | `NO`, `YES` |
| `MouseMiddleEmulation`, `TouchpadMiddleEmulation` | `YES`: pressing both buttons is a middle click | `NO` |
| `Touchpad` | `Enabled`, `Disabled` or `DisabledWithMouse` | `Enabled` |
| `TouchpadTapToClick`, `TouchpadTapAndDrag`, `TouchpadDragLock` | `YES` or `NO` | `YES`, `YES`, `NO` |
| `TouchpadTapButtons` | `LRM`: two fingers tap a right click and three a middle click; `LMR` the other way round | `LRM` |
| `TouchpadScrollMethod` | `TwoFinger`, `Edge` or `None` | `TwoFinger` |
| `TouchpadClickMethod` | `Default`, `Fingers` (two fingers right-click) or `Areas` (the bottom right corner) | `Default`: the touchpad's own |
| `TouchpadDisableWhileTyping` | `YES` or `NO` | `YES` |

```sh
waystep-wdwrite Settings KeyboardLayouts '(us, fr)'
waystep-wdwrite Settings KeyboardOptions '(grp:alt_shift_toggle)'
waystep-wdwrite Settings TouchpadTapToClick NO
```

A layout list XKB cannot compile is logged and replaced by the default
keymap. A device counts as a touchpad when libinput says it can tap.

Four-finger swipes on a touchpad are WayStep's. Swiping up shows every
window on the current workspace side by side over the dimmed desktop,
each on its own monitor and with its title under it, as macOS's Mission
Control does. `OverviewKey` opens it too: by default the window overview
key (F3 on Apple keyboards, the `XF86LaunchA` keysym). Clicking one
raises and focuses it. The arrow keys move from the focused window to
the others and Return picks the one chosen; Escape, `OverviewKey` or
another swipe closes the overview. Swiping down, or `TileWindowsKey`
(none by default), tiles the windows on the current workspace and on
the pointer's monitor in a grid, the most recently focused one in the
top left. A window that cannot be resized keeps its size, centred in
its cell. Swiping up or down again puts them back where they were, as
dragging one away does for that window. Swiping left goes to the next
workspace and right to the previous one, as macOS's swipes between
Spaces do. Other swipes, pinches and holds go to the program under the
pointer through pointer-gestures.

`SwipeUpAction`, `SwipeDownAction`, `SwipeLeftAction` and
`SwipeRightAction` choose what each swipe does: `Overview`,
`TileWindows`, `NextWorkspace`, `PreviousWorkspace` or `None`. The
Control Centre's Mouse & Touchpad page sets them, and its Keyboard
Shortcuts page sets the key bindings:

```sh
waystep-wdwrite Settings SwipeLeftAction None
waystep-wdwrite Settings OverviewKey '"Mod4+Tab"'
```

### Notifications

WayStep is the session's notification server (`org.freedesktop.Notifications`
on the session bus, specification 1.2), so `notify-send`, browsers, mail
programs and the like show their notifications in WINGs-style panels, with
the program's name, an icon, the summary, the body and a button for each
action. Clicking a notification runs its default action and dismisses it,
clicking a button runs that action, and the right button only dismisses
it. An action hands the program an activation token, so that it can raise
its window. Critical notifications have a red edge and stay until they are
dismissed. While a fullscreen window on the first display has the focus,
other notifications wait, and show for their whole timeout once it loses
the focus.

| Option | Value | Default |
| --- | --- | --- |
| `Notifications` | `NO` leaves the name to another server, such as mako | `YES` |
| `NotificationPosition` | `TopRight`, `TopLeft`, `BottomRight`, `BottomLeft` or `Top` of the first display, clear of panels and the Dock | `TopRight` |
| `NotificationTimeout` | Seconds a notification shows when it does not say how long | `5` |
| `NotificationDoNotDisturb` | `YES` shows only critical notifications | `NO` |

When another notification server owns the name first, WayStep logs that
and leaves it alone.

### Volume and brightness keys

The volume keys (`XF86AudioRaiseVolume`, `XF86AudioLowerVolume`,
`XF86AudioMute` and `XF86AudioMicMute`) and the brightness keys
(`XF86MonBrightnessUp` and `XF86MonBrightnessDown`) work whichever window
has the focus, and while the screen is locked. Each runs a separate
program, so that the compositor itself never talks to the sound server:

| Program | What it does |
| --- | --- |
| `waystep-volume up\|down [PERCENT]`, `set PERCENT`, `mute`, `mic-mute`, `get` | Changes the default output's volume by 5% (0 to 100%, keeping the balance), or mutes the output or the default input, through PipeWire's PulseAudio service (`pipewire-pulse`) or PulseAudio. Turning the volume up unmutes it. |
| `waystep-brightness up\|down [PERCENT]`, `set PERCENT`, `get` | Changes the backlight in `/sys/class/backlight` by 5%, never below 1%, choosing a firmware backlight before a platform one before a raw one. Without permission to write it, it asks logind, as `brightnessctl` does. |

Held down, the volume and brightness keys repeat at the keyboard's repeat
rate, at most ten times a second. After each change the program shows the
level in a popup at the bottom centre of the first display: a
notification with the `value` hint, which WayStep's notification server
draws as a bar, even in Do Not Disturb, and each popup replaces the last.
`-q` changes the level without the popup. With another notification
server, such as mako or dunst, it draws the popup instead.

### Blanking and locking

After `ScreenBlankDelay` seconds without input WayStep turns the displays
off, and the next key press, click or pointer motion turns them back on.
With `ScreenLock`, it locks the screen `ScreenLockDelay` seconds after
blanking by running `LockCommand`, which must be a locker that uses
ext-session-lock. The default is waystep-lock, WayStep's own locker, a
separate program from the waystep-lock source tree; swaylock and gtklock
work too. Programs that inhibit idleness, such as video players, keep the
displays on. With `LockOnSuspend`, WayStep also locks before the computer
sleeps, holding the sleep back for up to three seconds until the lock
shows, and `loginctl lock-session` locks it too; both go through logind on
the system bus.

| Option | Value | Default |
| --- | --- | --- |
| `ScreenBlankDelay` | Seconds; `0` never blanks (and never locks) | `300` |
| `ScreenDim` | `YES` dims the backlight to 30% 20 seconds before blanking (half the delay when it is shorter), until the next input | `YES` |
| `ScreenLock` | `YES` or `NO` | `YES` |
| `ScreenLockDelay` | Seconds after blanking | `0` |
| `LockOnSuspend` | `YES` or `NO` | `YES` |
| `LockCommand` | The locker, without a shell | `"waystep-lock -f"` |

When the locker is not installed, WayStep logs that instead of locking and
does not hold sleep back.

### Suspending, the power button and the lid

As GNOME and KDE do, WayStep suspends the computer after
`SuspendOnBatteryDelay` seconds without input on battery, or
`SuspendOnACDelay` plugged in, as UPower reports it. Programs that inhibit
idleness keep it awake. WayStep also takes the power button and the lid
from logind, with a `handle-power-key:handle-lid-switch` block inhibitor,
and does `PowerButtonAction` and `LidCloseAction` instead of logind's
`HandlePowerKey` and `HandleLidSwitch`. Closing the lid does nothing while
logind reports the laptop docked, with another display connected. Running
nested or headless, WayStep leaves all of this to the outer session.

| Option | Value | Default |
| --- | --- | --- |
| `SuspendOnBatteryDelay` | Seconds; `0` never suspends | `900` |
| `SuspendOnACDelay` | Seconds; `0` never suspends | `0` |
| `PowerButtonAction` | `Suspend`, `Hibernate`, `PowerOff`, `Lock` or `Nothing` | `Suspend` |
| `LidCloseAction` | `Suspend`, `Hibernate`, `PowerOff`, `Lock` or `Nothing` | `Suspend` |

### A low battery

On battery, WayStep watches UPower's charge and shows a notification when
it falls to `LowBatteryLevel` percent, and a critical one at
`CriticalBatteryLevel`. A minute after the critical one it does
`CriticalBatteryAction`, unless the charger is plugged in by then. With
`PowerSaverOnLowBattery`, power-profiles-daemon holds Power Saver from the
low level until the charger is plugged in, then goes back to the mode
before. Plugging in takes the warning away, and the next time the battery
runs down it warns again.

| Option | Value | Default |
| --- | --- | --- |
| `LowBatteryLevel` | Percent | `10` |
| `CriticalBatteryLevel` | Percent | `5` |
| `CriticalBatteryAction` | `Suspend`, `Hibernate`, `PowerOff`, `Lock` or `Nothing` | `Suspend` |
| `PowerSaverOnLowBattery` | `YES` or `NO` | `YES` |

### The keyboard's backlight

On a laptop with a lit keyboard, as a MacBook has, WayStep lights it at
`KeyboardBacklight` percent while the keyboard is in use, turns it off
after `KeyboardBacklightIdleDelay` seconds without input and while the
screen is blanked, and fades between levels. With `KeyboardBacklightAuto`
and a light sensor, it lights the keyboard only in low light: below 20
lux it comes on, above 60 it goes off, and in between it stays as it was.
Without a sensor the keyboard stays lit while in use. The backlight is the
first LED in `/sys/class/leds` with `kbd_backlight` in its name, as UPower
finds it, and logind sets it; the sensor is the first IIO device with an
illuminance reading, read every two seconds while the keyboard is in use.
Running nested or headless, WayStep leaves the backlight alone.

| Option | Value | Default |
| --- | --- | --- |
| `KeyboardBacklight` | Percent; `0` keeps it off | `50` |
| `KeyboardBacklightAuto` | `YES` or `NO` | `YES` |
| `KeyboardBacklightIdleDelay` | Seconds; `0` never turns it off | `30` |

### Window shadows

WayStep draws a soft shadow around windows it decorates, even when the
title bar, resize bar and border are hidden. The shadow is a size smaller
than KDE Breeze's default and grows larger and darker on the focused
window. WayStep skips fullscreen windows and leaves applications that
draw their own title bars to draw their own shadows. Turn shadows off with
`waystep-wdwrite Settings WindowShadows NO`; a running WayStep applies
it at once.

Frames have rounded outer corners, 6 pixels by default, and their shadows
follow them. Corners stay square where a tiled window meets another or the
screen's edge, and on maximized windows. Set the radius with
`waystep-wdwrite Settings FrameCornerRadius 10`, or 0 for square corners.

## Checking a setup

`scripts/protocols-test.sh` runs these protocols against a headless
WayStep with `tools/wlproto` (build it with `make -C tools`), and
`scripts/ime-bell-test.sh` runs the input method and bell protocols with
`tools/wlime`. `scripts/output-scale-test.sh` checks `OutputScales`,
scales set through output management, and the cursor theme and size
programs see. They do not
cover the DRM session, VT switching, cursor-shape, pointer constraints,
virtual keyboards or setting gamma ramps, which need real hardware or a
client that the tests do not have yet.

`scripts/robustness-test.sh PREFIX` runs a headless WayStep through broken
and missing configuration, a missing install, Xwayland failing to start,
clients killed in the middle of a move or resize, and outputs unplugged
while in use. Give it a build made with `-Dleak-check`, so that memory
left allocated at exit fails it too.

`scripts/keybinding-test.sh PREFIX` presses every key binding with no
window, with Wayland, X and shaded windows, and with a client killed right
after the press. It repeats the Wayland window and the killed client for
each `IconificationStyle` but `Random`, which picks one of the others. It
runs with the software renderer and, where there is a render node, with
GLES2: `--headless` alone never runs the GLES2 drawing code.

[release-checklist.md](release-checklist.md) lists the checks that need
real hardware.
