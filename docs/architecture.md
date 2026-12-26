# Architecture

waystep is one wlroots compositor process. A single `Server` owns
everything; wlroots signals drive it, and the code is split between
runtime modules that talk to wlroots and libraries that do not.

## Layers

| Directory | What lives there | Links wlroots |
| --- | --- | --- |
| `src/` | The running compositor: the server, windows, input, docks, menus, workspaces and protocols | yes |
| `src/ui/` | Window Maker's own panels (dialogs, Inspector, switch panel, balloons) | yes |
| `src/wm/` | Window manager logic ported from Window Maker without the display: placement, move and resize, maximize, menus, icons, the pager's geometry | no |
| `src/config/defaults/` | The global defaults WayStep installs besides wstk's: State and Global | no |
| `src/render/` | `PixelBuffer`, the one wlroots buffer type, and the GLES and XBM helpers | only `buffer.zig` |
| `src/tools/` | The configuration tools that need WayStep's own code (`waystep-seticons`, `waystep-volume` and the like); `src/wtools.zig` builds every tool once per name | no |
| wstk (`../wstk`) | The toolkit, imported as `@import("wstk")`: the WINGs widgets, raster images (wrlib), Xft-compatible text, property lists and the defaults domains, textures and themes, and the code of the other configuration tools | no |

A library module takes an allocator from its caller and never imports a
runtime module, so `zig build test` runs it without wlroots; wstk's own
`zig build test` runs the toolkit's tests. A runtime module draws on a
library: `menus.zig` puts `wm/menu.zig`'s menus on screen,
`workspaces.zig` wraps `wm/workspace.zig`, `interact.zig` runs
`wm/moveres.zig`, and `pager.zig` animates `wm/wsmap.zig`.

`src/c.h` lists every C header. The build translates it once and modules
import it as `@import("c")`. The compositor calls wlroots and libpng
directly. `child.zig` launches commands and reaps child processes.

## The server

`main.zig` parses the command line, sets up logging and creates the
`Server` (`server.zig`). The server owns the wlroots objects (display,
backend, scene, seat, cursor, outputs, keyboards) and one value for each
part of the window manager:

| Field | Module | Responsibility |
| --- | --- | --- |
| `views` | `view.zig` | Managed windows, xdg or X, in focus order; `frame.zig` draws their decorations |
| `xwayland` | `xwayland.zig` | X clients and Window Maker's X hints |
| `workspaces` | `workspaces.zig` | The workspace list, switching, the Clip's workspace tile |
| `icons` | `icons.zig` | Application icons, miniwindows, the Dock, Clips and drawers (`docks.zig`, `drawers.zig`, `dockapps.zig`, `iconmenus.zig`) |
| `dock_items` | `dockitems.zig` | waystep-dock-v1, which WayStep implements itself: Wayland programs shown on Dock tiles |
| `menus` | `menus.zig` | The root, window list, window and workspace menus |
| `interact` | `interact.zig` | Interactive move, resize and selection |
| `pager` | `pager.zig` | The workspace pager |
| `overview` | `overview.zig` | The four-finger swipe up's overview of the windows, laid out by `wm/overview.zig` |
| `anim` | `anim.zig` | Shade, iconify and slide animations |
| `ui` | `ui/ui.zig` | Panels, the Run dialog, Alt+Tab |
| `protocols` | `protocols.zig` | Layer shell, foreign toplevel, activation, idle, session lock, pointer constraints, output management, VT switching |
| `settings` | `settings.zig` | The Settings and WindowAttributes domains, reloaded when they change |
| `keys`, `shortcuts` | `keybind.zig`, `shortcuts.zig` | Key bindings and window shortcuts |
| `ipc` | `ipc.zig` | The control socket that `waystepctl` (`ctl.zig`) and the tests use |

Everything on screen is a node in one scene graph: trees, solid
rectangles and buffers, stacked in the server's `levels`, with the trees
that show client surfaces among them. Modules build and query it only
through `scene.zig` (`scene.Tree`, `scene.Buffer`, `scene.Output` and the
rest). The graph is WayStep's own, a port of wlroots' `wlr_scene` that
draws with wlroots render passes and so works with every wlroots
renderer. A node a click can land on carries a
`frame.NodeTag` (`scene.Node.setTag`), which the hit test returns.

Modules reach each other through the server: a key binding calls
`s.workspaces.switchTo(i)`, and a menu entry calls
`s.icons.hideOthers(v)`. Each module registers its own wlroots listeners
with the helpers in `wl.zig` and removes them when its object goes away.

`session.zig` covers the process lifecycle: command-line flags, saving and
restoring the session, restart and exit. `wmaker_inst.zig` installs the
default configuration on the first start.

## Memory

The runtime modules share one allocator, `alloc.gpa` (`alloc.zig`). It is
libc's allocator in the compositor and `std.testing.allocator` in unit
tests, so a test that leaks through a runtime module fails. Libraries never
use it: they take an allocator as a parameter or a field.

`zig build -Dleak-check` makes `alloc.gpa` a `std.heap.SafeAllocator`
that lists, with a stack trace, every allocation still live when the
compositor exits, and makes the configuration tools allocate through the
checked allocator instead of the process arena. `Server.destroy` frees
everything, so a clean run lists nothing.

## Errors and logging

Functions that can fail return an error union. The wlroots callback at the
top of the call chain handles the error, usually by logging it and leaving
state as it was. Painting stays best effort: a glyph that cannot be drawn
does not stop a frame.

Every module logs through `std.log.scoped(.module)`. `main.zig` routes
std.log into wlroots' logger, so `--debug` turns on debug messages from
waystep and wlroots alike.

## Tests

`src/tests.zig` is the root of the unit tests and imports every module
that has tests. The runtime modules it imports must not pull wlroots calls
into the test binary, so their tests exercise pure functions only. The
scripts in `scripts/` compare waystep's screen with Window Maker's under
Xwayland; see the comment at the top of each script. Pixel parity is no
longer a goal, so they are regression checks: a difference means the
drawing changed, which may be intended.
