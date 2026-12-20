# Changelog

## 0.1.0

The first release. WayStep is a Wayland compositor based on Window Maker
0.96.0, written in Zig on wlroots 0.20. It began as a reimplementation of
Window Maker and now changes where Wayland calls for it.

### What it does

- Window Maker's window management: frames and title bar buttons, move
  and resize with the mouse and keyboard, shading, maximize variants,
  placement, focus modes, window shortcuts, hot corners and key bindings.
- Resizing from any edge or corner of a frame, through a grab area
  `ResizeEdgeWidth` pixels outside it, with a matching cursor. Windows
  resize live by default (`OpaqueResize`): the client gets one size at a
  time and the edges not being dragged stay put. Dragged edges snap to
  the screen and to neighbouring windows within `ResizeSnapDistance`;
  Shift keeps the shape, Ctrl resizes about the centre, and
  double-clicking an edge maximizes along its axis.
- Tiling by dragging: a window dragged to a screen edge or corner shows
  where it will go and fills that half or quarter when let go (on by
  default with `WindowSnapping`; the top edge maximizes). Dragging it
  away restores its size. Resizing a tiled window moves the split it
  shares with the tiled windows beside it. Tiled windows cast the
  smaller unfocused shadow, and none on a side another tiled window or
  the screen's edge covers.
- Workspaces with the Clip, the workspace pager, the switch panel, and
  window, workspace and root menus, including menu files with `#include`
  and macros, pipe menus and property list menus.
- Application icons, miniwindows, the Dock, Clips, drawers and X dockapps,
  with their menus, balloons and animations, and the window inspector.
- Wayland programs on Dock tiles through WayStep's own protocol,
  waystep-dock-v1, as waystep-tray uses it: a program takes one or more
  tiles, moves like a dockapp and keeps its slot by app_id.
- Themes, styles, icon sets and workspace backgrounds from Window Maker's
  files; PNG, JPEG, TIFF, WebP, SVG, XPM and PNM images. Docked
  applications' icons are cached as PNG.
- X programs through Xwayland, with Window Maker's X hints and XDND drops
  on Dock and Clip tiles. X games and players go fullscreen when they set
  `_NET_WM_STATE_FULLSCREEN`, before mapping or with a client message.
  A game that sets a lower resolution through RandR goes fullscreen at
  that size, and Xwayland scales it up to fill the display; a fullscreen
  window keeps its size when the client asks for another.
- Explicit sync (linux-drm-syncobj-v1) where the GPU driver supports it:
  WayStep draws or shows a program's frame once the GPU has finished it,
  and tells the program when it may reuse the buffer. Xwayland and
  Vulkan programs use it, and NVIDIA's driver needs it to avoid flicker
  and frames out of order.
- Variable refresh rate (FreeSync, G-Sync, VRR) on monitors that support
  it, while a fullscreen window shows on them by default, and tearing
  (tearing-control-v1) for fullscreen games that ask for it. The
  `OutputLayout` settings `AdaptiveSync` and `AllowTearing` change both;
  output management tools turn the variable rate on or off for the
  session.
- Wayland programs that ask for fullscreen before their window maps, as
  SDL games do, start fullscreen.
- Pointer locks and confinement take effect as soon as the pointer is on
  the program's surface and in its region, not on the next motion. A
  confined pointer slides along the region's edge instead of stopping
  short of it. A lock or confinement holds only while its program has
  the keyboard focus, so switching away from a game frees the pointer,
  and a lock that ends leaves the cursor where the program said its own
  cursor was.
- A fullscreen window, or one without decorations that fills its
  display as older games make, stays above the Dock and other windows
  only while it has the focus, or while the focus is on another display.
  A window switched to shows over it. Notifications other than critical
  ones wait until it loses the focus.
- Wayland windows that draw shadows around themselves sit inside their
  frames, and windows that draw their own title bar, such as Firefox and
  GTK windows with a header bar, get no frame unless their
  IgnoreDecorationChanges attribute is set. Their own minimize buttons,
  and X programs' requests to iconify, miniaturize the window.
- On MacBooks with a camera notch, windows keep out of the strip beside
  it (`Notch` in `OutputLayout`).
- Framed windows cast a soft drop shadow like KDE's Breeze decoration, a
  size smaller; the focused window's is larger and darker.
- What a Wayland session needs from its compositor: layer shell panels,
  session locking, idle notification and inhibition, output management
  and power, gamma control, foreign toplevels, activation, virtual input,
  pointer constraints, cursor shapes, keyboard shortcut inhibition,
  xdg-foreign and modal dialogs (xdg-dialog-v1). See
  [docs/session.md](docs/session.md).
- Input methods (IBus, fcitx5) through text-input-v3 and input-method-v2,
  with the candidate list at the text cursor, and the system bell
  (xdg-system-bell-v1), which flashes the window's title bar or, with the
  new BellMode option, plays a sound or does nothing.
- Text fields in the panels that select with the mouse and keyboard,
  repeat held keys, and copy and paste through the Wayland clipboard and
  primary selection.
- Several outputs as Xinerama heads, at mixed and fractional scales.
- Each monitor's scale chosen from its size and resolution as KDE Plasma
  chooses it, with the new OutputScales option to set it per output; the
  cursor theme and size from the new CursorTheme and CursorSize options,
  `XCURSOR_THEME` and `XCURSOR_SIZE`, or the desktop settings, sharp on
  scaled monitors and passed on to programs and Xwayland.
- The new OutputLayout option keeps each monitor's mode, position, scale
  and whether it is used, by make, model and serial number, so the
  setting follows the monitor to another connector.
- Keyboard layouts, model, XKB options and key repeat from the new
  KeyboardLayouts, KeyboardModel, KeyboardOptions and KeyRepeat options,
  and libinput settings for mice and touchpads from the new LeftHanded,
  Mouse* and Touchpad* options, applied to every device when it is plugged
  in and when the options change.
- A notification server (org.freedesktop.Notifications) that shows
  notifications as WINGs-style panels with icons and action buttons, with
  the new Notifications, NotificationPosition, NotificationTimeout and
  NotificationDoNotDisturb options.
- Volume and brightness keys, which run the new `waystep-volume` and
  `waystep-brightness` and show the level in a popup at the bottom of the
  screen.
- Blanking the screen after ScreenBlankDelay and locking it with
  LockCommand (waystep-lock) after ScreenLockDelay, before the computer sleeps
  (LockOnSuspend) and on `loginctl lock-session`.
- Suspending after SuspendOnBatteryDelay or SuspendOnACDelay without
  input, and the power button and lid taken from logind to do
  PowerButtonAction and LidCloseAction.
- Dimming the backlight before the screen blanks (ScreenDim); warnings as
  the battery runs low, CriticalBatteryAction when it is nearly empty, and
  Power Saver while it is low (PowerSaverOnLowBattery).
- The keyboard's backlight lit at KeyboardBacklight percent, only in low
  light where there is a light sensor (KeyboardBacklightAuto), and off
  after KeyboardBacklightIdleDelay seconds without input or while the
  screen is blanked.
- Text in menus, title bars, dialogs, the pager and the workspace name,
  and the menu arrows, check marks and diamonds, the close and miniaturize
  buttons, the Clip's arrows and the marks in panels' controls, drawn at
  the monitor's resolution, so they stay sharp on scaled monitors.
- Panels and WayStep's own programs drawn in a look borrowed from Haiku,
  with square frames to match the title bars: a lighter neutral gray,
  gradient buttons, a ring around the default button and the focused text
  field, slightly rounded buttons, pop-up buttons and text fields, check
  boxes with check marks, sliders filled up to the thumb, white lists and
  fields with a light blue selection, and scrollers with an arrow at each
  end. Menus are flat by default, with a gray highlight, solid submenu
  arrows and, with WindowShadows, a shadow.
- A Genie IconificationStyle, now the default: miniaturizing, hiding and
  restoring bend the window's contents down a funnel into its icon, with
  smooth edges, drawn by the GPU. Maximizing, unmaximizing and
  fullscreen stretch the window to its new size with a slight overshoot,
  keeping its title bar and borders their size, and fade into it once
  the program has redrawn. Opening a window fades it in as it grows from
  90% of its size, and closing one fades it out as it shrinks, as GNOME,
  KDE, macOS and Windows do. DisableAnimations turns them all off.
- Configuration in the XDG directories (`~/.config/waystep` and the like),
  imported from `~/GNUstep` on the first start, or else set up from the
  installed defaults as `wmaker.inst` does. The defaults domains are
  Settings, WindowAttributes, RootMenu, Global and State; files with
  Window Maker's names for them are renamed when WayStep or a tool
  starts, and the tools accept the old names.
- An Applications menu built from XDG desktop entries.
- `waystep-default`, which the menus and the default Dock tile use to run
  your default terminal (`xdg-terminal-exec`, `xdg-terminals.list`,
  `$TERMINAL` or a common terminal), web browser, file manager and mail client (from
  `mimeapps.list`, or `xdg-open`) instead of xterm and firefox.
- `waystep-setstyle`, `waystep-getstyle`, `waystep-seticons`,
  `waystep-geticonset`, `waystep-wdwrite`, `waystep-wdread` and
  `waystep-setbg`, Window Maker's configuration tools writing the XDG
  directories, and `waystepctl` to control a running session.
- An Info panel that shows the Wayland session: versions, renderer,
  Xwayland, outputs and memory, with WayStep's and Window Maker's
  copyrights.
- `zig build install` with `--prefix`, `DESTDIR`, `-Ddatadir` and
  `-Dsysconfdir`, and a `wayland-sessions` entry for display managers.
- The session's display passed to D-Bus and systemd, and a
  `waystep-portals.conf` that picks the GTK portal, so GTK programs no
  longer wait minutes for a desktop portal that cannot start.
- A `waystep-session.target` user unit that binds
  `graphical-session.target`, started with the session and stopped when it
  ends, so the portals no longer outlive one session and break the next.

### Robustness

- A missing, unreadable or malformed configuration file, a missing global
  defaults directory, missing images, fonts that do not exist and an
  Xwayland that fails to start are logged, and WayStep carries on with
  its defaults.
- Defaults files, menu files and pipe menu output longer than 16 MiB are
  refused instead of read whole.
- A client that dies in the middle of a move or resize, and an output
  that goes away while in use, leave the session working.
- `zig build -Dleak-check` builds programs that report memory still
  allocated when they exit.

### Known gaps

- Xwayland windows are not scaled on scaled outputs: wlroots 0.20 has no
  Xwayland scale.
- On scaled outputs, images in panels are enlarged from their scale 1
  drawing, so they look soft at scale 2.
- Windows are not moved back on screen when their output is unplugged or
  made smaller.
- `waystep-setbg` only saves the background setting, which WayStep then
  draws; it does not paint anything itself.
- WPrefs.app is not included. Window Maker's WPrefs writes `~/GNUstep`,
  which WayStep reads only on its first start.
- The Dock and Clip keep to the screen's top corners even when a panel
  reserves that edge.
- GIF images do not load.
- The icon window of an X client that is not a dockapp is not shown.
- Files dropped on Dock and Clip tiles arrive only from X clients, by
  XDND; Wayland drags are not accepted yet.
- Drawing tablets are not supported: a pen moves the pointer only when
  the tablet also presents itself as a mouse.
- WayStep needs at least one font that fontconfig finds, and stops at
  startup without one.
- There are no man pages; `waystep --help` and the README document the
  options.
- The DRM session, VT switching, several monitors at mixed scales, and
  tablet and virtual keyboard input were not tested on hardware before
  this release; [docs/release-checklist.md](docs/release-checklist.md)
  lists the checks to run.
