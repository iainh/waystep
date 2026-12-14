# Licensing

WayStep is free software under the GNU General Public License, version 2 or (at your option) any later version, the same terms as Window Maker. `COPYING` holds the licence text, copied from Window Maker 0.96.0.

SPDX-License-Identifier: GPL-2.0-or-later

WayStep reimplements Window Maker function by function, so most of its code is a derivative of Window Maker and its libraries. The sections below record where each part comes from and the terms of the third-party files in the tree.

## Code ported from Window Maker

Window Maker is Copyright (c) 1997-2003 Alfredo K. Kojima, Copyright (c) 1998-2003 Dan Pascu, Copyright (c) 2014-2023 the Window Maker Team, and its other contributors (see Window Maker's `AUTHORS`).

| Window Maker 0.96.0 source | Its licence | WayStep files |
|---|---|---|
| `src/` (the window manager) | GPL-2.0-or-later | `src/wm/`, `src/frame.zig`, `src/view.zig`, `src/server.zig` and the other window manager code |
| `src/texture.c`, `src/def_pixmaps.h`, `src/pixmap.c` | GPL-2.0-or-later | `src/wm/texture.zig`, `src/wm/pixmaps.zig`, `src/wm/theme.zig` |
| `wrlib/` (libwraster) | LGPL-2.0-or-later | `src/render/raster.zig`, `src/render/raster/` |
| `WINGs/` (libWINGs, libWUtil) | LGPL-2.0-or-later | `src/config/`, `src/render/font.zig` (WMFont handling) |
| `WindowMaker/Defaults/` | GPL-2.0-or-later | `src/config/defaults/WindowMaker.in`, `src/config/defaults/WMWindowAttributes.in`, `src/config/defaults/WMState.in`, `src/config/defaults/WMGLOBAL` |
| `WindowMaker/` (menus, styles, themes, icons, pixmaps, backgrounds, scripts) | GPL-2.0-or-later, with the exceptions under Images | `data/WindowMaker/`, copied unchanged except that the default menus and the `autostart.sh` and `exitscript.sh` comments name WayStep, and WayStep's own icons replace some of Window Maker's (see Images) |

Section 3 of the GNU Library General Public License version 2 allows LGPL code to be distributed under the GPL, which is how the wrlib and WINGs ports are licensed here.

Parts of wrlib carry their own origins, which the port keeps:

- `alpha_combine.c` is based on the GIMP 1.1.24 (Copyright (C) 1995 Spencer Kimball and Peter Mattis), under the same LGPL.
- The smooth scaler in `scale.c` is Dale Schumacher's filtered image rescaling from Graphics Gems III, in the public domain.
- The PNM reading helpers in `load_ppm.c` come from Netpbm: Copyright (C) 1988 by Jef Poskanzer. "Permission to use, copy, modify, and distribute this software and its documentation for any purpose and without fee is hereby granted, provided that the above copyright notice appear in all copies and that both that copyright notice and this permission notice appear in supporting documentation. This software is provided "as is" without express or implied warranty."

## Code ported from other X libraries

`src/render/raster/load_xpm.zig` ports the XPM parser of libXpm 3.5 (`parse.c` and `data.c`), which libwraster uses to read XPM files:

> Copyright (C) 1989-95 GROUPE BULL
>
> Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL GROUPE BULL BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
>
> Except as contained in this notice, the name of GROUPE BULL shall not be used in advertising or otherwise to promote the sale, use or other dealings in this Software without prior written authorization from GROUPE BULL.

`src/render/raster/color.zig` follows libX11's colour string parsing (`XParseColor` and the Xcms "rgb:" parser), and `src/render/font.zig` ports libXft 2.3.9 and the X server's XRender glyph compositing. Both libraries are under X11-style permissive licences from The Open Group, Keith Packard and others.

## Data files

- `src/render/raster/color_names.zig` holds the X colour names from xorg's `rgb.txt` (app/rgb):

  > Copyright 1985, 1989, 1998 The Open Group
  >
  > Permission to use, copy, modify, distribute, and sell this software and its documentation for any purpose is hereby granted without fee, provided that the above copyright notice appear in all copies and that both that copyright notice and this permission notice appear in supporting documentation.
  >
  > The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
  >
  > THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE OPEN GROUP BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
  >
  > Except as contained in this notice, the name of The Open Group shall not be used in advertising or otherwise to promote the sale, use or other dealings in this Software without prior written authorization from The Open Group.

- `protocol/xdg-shell.xml` (Copyright 2008-2013 Kristian Høgsberg, 2013 Rafael Antognolli, 2013 Jasper St. Pierre, 2010-2013 Intel Corporation), `protocol/wlr-layer-shell-unstable-v1.xml` (Copyright 2017 Drew DeVault), `protocol/wlr-output-power-management-unstable-v1.xml` (Copyright 2019 Purism SPC) and `protocol/wlr-gamma-control-unstable-v1.xml` (Copyright 2015 Giulio Camuffo, 2018 Simon Ser) are under the MIT-style licences stated in each file.

## Images

- `GNUstepGlow.xpm` (the Dock's icon) and `Shell.png`, in `src/render/raster/testdata/`, are by Banlu Kemiyatorn and come from Window Maker, which distributes them under the "do What The Fuck you want to Public License" version 1.0 (Copyright (C) 2000 Banlu Kemiyatorn; `COPYING.WTFPL` holds the licence).
- In `data/WindowMaker/Icons/`, Banlu Kemiyatorn's `GNUstepGlow`, `Magnify`, `Terminal`, `TerminalGNUstep` and `TerminalLinux` (`.tiff` and `.xpm`) and `ICQ.png`, `Jabber.png`, `Mozilla.png` and `XChat.png` are under the same WTFPL version 1.0, as Window Maker's `COPYING.WTFPL` lists them. The icons by Marco van Hylckama Vlieg that `data/WindowMaker/Icons/README` lists are under the GPL, as Window Maker's README states. The other images in `data/WindowMaker/` are part of Window Maker and under its GPL.
- WayStep's own icons, listed in `data/WindowMaker/Icons/README.WayStep`, are new drawings made for WayStep and under its licence: the `.png` files in `data/WindowMaker/Icons/` named there, and everything in its `128/` and `256/` directories. They replace Window Maker's `Ear.png`, `Ftp.png`, `Mouth.png`, `Pen.png`, `Pencil.png`, `Shell.png` and `Speaker.png`.
- `tile.xpm` and `swtile.png` in `src/render/raster/testdata/` come from Window Maker's `WindowMaker/Pixmaps` under the GPL.
- The button and menu-indicator images in `src/wm/pixmaps.zig` come from Window Maker's `src/def_pixmaps.h` under the GPL.
- The other files in `src/render/raster/testdata/` were made for the tests: the PNG and JPEG files by `tools/raster-golden/golden.c`, the TIFF and WebP files with Pillow, and the PNM, XPM and SVG files by hand. They are part of WayStep and under its licence.

## Libraries WayStep links

WayStep links against wlroots (MIT), libwayland (MIT), xkbcommon (MIT), pixman (MIT), libdrm (MIT), FreeType (FreeType License or GPL-2.0; WayStep uses it under the GPL-2.0), fontconfig (MIT-style), libpng (libpng License), libjpeg-turbo (IJG and BSD-style licences), libtiff (libtiff License), libwebp (BSD-3-Clause), librsvg with cairo and GLib (LGPL-2.1-or-later), libxcb and xcb-util (MIT), and the C library. The Zig standard library is under the MIT licence.

The test tools in `tools/` also link libX11, libXtst, libXft and, for the golden generators, the reference Window Maker's libwraster (LGPL-2.0-or-later), none of which are part of the WayStep binary.
