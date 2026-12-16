# Licensing

WayStep is free software under the GNU General Public License, version 2 or (at your option) any later version, the same terms as Window Maker. `COPYING` holds the licence text, copied from Window Maker 0.96.0.

SPDX-License-Identifier: GPL-2.0-or-later

WayStep reimplements Window Maker function by function, so most of its code is a derivative of Window Maker and its libraries. The sections below record where each part comes from and the terms of the third-party files in the tree.

## The toolkit

WayStep builds on wstk, the WayStep Toolkit (`../wstk`), which came out of this tree: the WINGs and wrlib ports, Xft-compatible text, the defaults domains, textures and themes, and the configuration tools' code. It is under the same GPL-2.0-or-later, and its `LICENSING.md` records where those files come from, including the libXpm, libX11 and Netpbm code and the X colour names they carry.

## Code ported from Window Maker

Window Maker is Copyright (c) 1997-2003 Alfredo K. Kojima, Copyright (c) 1998-2003 Dan Pascu, Copyright (c) 2014-2023 the Window Maker Team, and its other contributors (see Window Maker's `AUTHORS`).

| Window Maker 0.96.0 source | Its licence | WayStep files |
|---|---|---|
| `src/` (the window manager) | GPL-2.0-or-later | `src/wm/`, `src/frame.zig`, `src/view.zig`, `src/server.zig` and the other window manager code |
| `WindowMaker/Defaults/` | GPL-2.0-or-later | `src/config/defaults/State.in`, `src/config/defaults/Global` |
| `WindowMaker/` (menus, styles, themes, icons, pixmaps, backgrounds, scripts) | GPL-2.0-or-later, with the exceptions under Images | `data/WindowMaker/`, copied unchanged except that the default menus and the `autostart.sh` and `exitscript.sh` comments name WayStep, and WayStep's own icons replace some of Window Maker's (see Images) |

## Data files

- `protocol/xdg-shell.xml` (Copyright 2008-2013 Kristian Høgsberg, 2013 Rafael Antognolli, 2013 Jasper St. Pierre, 2010-2013 Intel Corporation), `protocol/wlr-layer-shell-unstable-v1.xml` (Copyright 2017 Drew DeVault), `protocol/wlr-output-power-management-unstable-v1.xml` (Copyright 2019 Purism SPC) and `protocol/wlr-gamma-control-unstable-v1.xml` (Copyright 2015 Giulio Camuffo, 2018 Simon Ser) are under the MIT-style licences stated in each file.

## Images

- In `data/WindowMaker/Icons/`, Banlu Kemiyatorn's `GNUstepGlow`, `Magnify`, `Terminal`, `TerminalGNUstep` and `TerminalLinux` (`.tiff` and `.xpm`) and `ICQ.png`, `Jabber.png`, `Mozilla.png` and `XChat.png` are under the same WTFPL version 1.0, as Window Maker's `COPYING.WTFPL` lists them. The icons by Marco van Hylckama Vlieg that `data/WindowMaker/Icons/README` lists are under the GPL, as Window Maker's README states. The other images in `data/WindowMaker/` are part of Window Maker and under its GPL.
- WayStep's own icons, listed in `data/WindowMaker/Icons/README.WayStep`, are new drawings made for WayStep and under its licence: the `.png` files in `data/WindowMaker/Icons/` named there, and everything in its `128/` and `256/` directories. They replace Window Maker's `Ear.png`, `Ftp.png`, `Mouth.png`, `Pen.png`, `Pencil.png`, `Shell.png` and `Speaker.png`.

## Libraries WayStep links

WayStep links against wlroots (MIT), libwayland (MIT), xkbcommon (MIT), pixman (MIT), libdrm (MIT), FreeType (FreeType License or GPL-2.0; WayStep uses it under the GPL-2.0), fontconfig (MIT-style), libpng (libpng License), libjpeg-turbo (IJG and BSD-style licences), libtiff (libtiff License), libwebp (BSD-3-Clause), librsvg with cairo and GLib (LGPL-2.1-or-later), libxcb and xcb-util (MIT), and the C library. The Zig standard library is under the MIT licence.

The test tools in `tools/` also link libX11, libXtst and libXft, none of which are part of the WayStep binary.
