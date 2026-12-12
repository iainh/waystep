# Release checklist: checks on real hardware

These are the 0.1.0 checks that need a real machine: the headless tests
cannot open a DRM session, switch consoles, drive two monitors or see
tablet and virtual keyboard devices. Install the release build
(`zig build -Doptimize=ReleaseSafe --prefix /usr -Dsysconfdir=../etc
install`) and run each check. Keep the log of each session:

```sh
waystep --debug 2>~/waystep.log
```

After each session, `grep -iE 'panic|error' ~/waystep.log` should show
nothing beyond Xwayland's keymap warnings.

## DRM session from a console

1. Switch to a free console (Ctrl+Alt+F3), log in, and run `waystep`.
   Expect: the desktop appears on every monitor, with the Dock at the top
   right and the Clip at the top left; the mouse and keyboard work.
2. Open a terminal from the root menu's Terminal entry (right-click the
   desktop), type in it, move and resize it, then start an X program such
   as `xterm`. Expect: the terminal is the one you chose as your default
   (`waystep-default -n terminal` prints it); both work; the X window has
   a WayStep frame.
3. Choose Exit from the root menu and confirm. Expect: you are back at the
   console prompt with no error printed, and the console text is readable.
4. From a display manager (GDM, SDDM or greetd), pick WayStep on the login
   screen. Expect: the same desktop starts; logging out with Exit returns
   to the login screen.

## Switching consoles

1. In a running session, press Ctrl+Alt+F2, then come back with the key
   for WayStep's console (Ctrl+Alt+F3 above, or F1/F7 under a display
   manager). Expect: the other console shows; on return the desktop is
   redrawn as it was and the mouse and keyboard still work.
2. Lock the screen (`waystep-lock`), switch away and back. Expect: the
   switch works while locked, and the screen is still locked on return.
3. Switch away while dragging a window, then come back. Expect: the drag
   has ended or ends on the next click; nothing is stuck.

## Automatic scale and the cursor theme

Start WayStep with no `OutputScales` and no `CursorTheme` in
`~/.config/waystep/WindowMaker`.

1. Find the `automatic scale` line for each monitor in WayStep's log (its
   standard error, or the display manager's session log), and run
   `wlr-randr`. Expect: each monitor's size in mm and scale; a 4K 27"
   monitor at 1.7, a 1080p 24" at 1, a 14" 2880x1800 laptop panel at 2.
   Note any monitor that lands on a scale that looks wrong, with its size.
2. Plug in a projector or TV if one is at hand. Expect: a projector that
   reports no size or 16x9 cm starts at 1; a large TV at 4K starts near 2.
3. `waystep-wdwrite WindowMaker OutputScales '{ "DP-1" = 1.25; }'` with
   a real output name. Expect: that monitor changes at once; others keep
   theirs. Set it to `Auto` and expect the automatic scale back.
4. `wlr-randr --output DP-1 --scale 1.5`, unplug that monitor and plug it
   back. Expect: it comes back at 1.5. Restart WayStep: expect the
   automatic or `OutputScales` scale again.
5. Expect: the pointer is your desktop's cursor theme (the one set in
   Plasma or GNOME, or `XCURSOR_THEME`), not the X core arrows, and it is
   sharp, not blocky, on the scaled monitor. Move it between monitors at
   different scales: it keeps the same size.
6. In a terminal started from the root menu, `echo $XCURSOR_THEME
   $XCURSOR_SIZE`. Expect: the theme and size WayStep logged. Hover a
   link in a GTK 4 or Qt 6 program (cursor-shape) and over an X program's
   window (`xterm`, `xeyes`). Expect: the same theme everywhere.
7. `waystep-wdwrite WindowMaker CursorSize 48`. Expect: the pointer over
   the desktop grows at once; programs started afterwards use 48.

## Two monitors at mixed scales

Use one monitor at scale 1 and one at scale 2 (or 1.5), for example with
`wlr-randr --output DP-1 --scale 2`.

1. Expect: frames, menus, the Dock, Clip and icons are sharp on the scaled
   monitor and the same logical size on both. Text is sharp; images in
   panels and the workspace name are a little soft (a known gap).
2. Drag a Wayland window and an X window from one monitor to the other.
   Expect: both move across; the Wayland window becomes sharp on the
   scaled monitor, the X window stays at scale 1 (a known gap).
3. Maximize a window on each monitor. Expect: it fills that monitor only,
   below any panel.
4. Change a scale while running (`wlr-randr`), and rearrange the monitors
   (`wlr-randr --pos` or `wdisplays`). Expect: the chrome redraws at the
   new scale and the Dock follows the right edge.
5. Unplug the second monitor with a window on it, then plug it back.
   Expect: WayStep keeps running and the remaining monitor keeps working.
   The window stays where it was and may be off screen until the monitor
   returns (a known gap).

## Tablet input

1. Plug in a drawing tablet and move the pen over it.
   Expect: WayStep keeps running. Tablets are not supported in 0.1.0, so
   the pen moves the pointer only if the tablet also presents itself as a
   mouse; note which it does.
2. Unplug the tablet. Expect: nothing changes.

## Virtual keyboard input

1. Focus a terminal and run `wtype hello` from another terminal (or
   `sleep 2; wtype hello` and focus the first one).
   Expect: "hello" is typed into the focused window.
2. Run `wtype -M alt -k Tab -m alt`. Expect: Alt+Tab switches windows as
   the physical keys do.
3. If you use an on-screen keyboard (squeekboard, wvkbd), type into a
   Wayland window and an X window. Expect: both receive the keys.
4. Plug in and unplug a second physical keyboard while typing. Expect:
   both keyboards type, and unplugging one leaves the other working.
