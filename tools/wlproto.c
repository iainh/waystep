/*
 * wlproto: exercises waystep's desktop protocols from the client side.
 *
 * Usage:
 *   wlproto panel top|bottom|left|right SIZE RRGGBB [exclusive|ondemand]
 *       a layer-shell panel along an edge that reserves SIZE pixels
 *   wlproto prompt W H RRGGBB
 *       an overlay in the middle of the screen that takes the keyboard
 *       exclusively, as an authentication prompt does; prints "enter"
 *       and "leave" as the keyboard comes and goes, and "key N"
 *   wlproto lock MS RRGGBB [die]
 *       locks the session and fills each output; unlocks after MS
 *       milliseconds, or with "die" exits without unlocking
 *   wlproto idle MS
 *       prints "idled" and "resumed" for an MS idle timeout
 *   wlproto inhibit
 *       holds an idle inhibitor on a small bottom-layer surface
 *   wlproto toplevels [activate|close|minimize|unminimize|maximize TITLE]
 *       lists the windows ("title|app_id|states"), acts on the one titled
 *       TITLE, then lists them again
 *   wlproto outputs [X Y [SCALE]]
 *       lists the heads; with X Y moves the first one there, and with
 *       SCALE also sets its scale
 *   wlproto pointer DX DY
 *       moves a virtual pointer by DX DY
 *   wlproto click X Y [left|right]
 *       moves a virtual pointer to X Y in the layout and clicks there
 *   wlproto power on|off
 *       turns the first output on or off and prints the mode it reports
 *   wlproto gamma
 *       sets identity gamma ramps on the first output; prints "set", or
 *       "failed" when the output has none
 *   wlproto popup RRGGBB
 *       a 30-pixel top panel with a 100x60 popup below it, made the way
 *       waybar makes its tooltips; prints "shown" once the popup is up
 *   wlproto dock APP_ID RRGGBB [move]
 *       a waystep-dock-v1 dock item drawing each tile in RRGGBB with a
 *       black edge; prints "tile_size N", "orientation N" and
 *       "configure WxH" as they come and "ready" once mapped. Reads
 *       lines from stdin: "tiles N" asks for N tiles, "popup" opens a
 *       40x40 RRGGBB popup left of the first tile, and "undock" destroys
 *       the dock item, which makes the toplevel a window. With "move" a
 *       button press on it starts xdg_toplevel.move. With "menu" a right
 *       click opens a grabbing 100x60 popup at the pointer, which may
 *       slide and flip, and prints "menu X Y" with the place it is given
 *       (relative to the item); keys reaching the popup print "key N",
 *       and Escape closes it ("closed"). "icon N" sets the toplevel an
 *       xdg-toplevel-icon of one N x N buffer.
 *   wlproto hostile subsurface|margins|layer-size|geometry|transform
 *       a client sending values at the ends of int32 that wlroots
 *       accepts: a window with subsurfaces at INT32_MAX and INT32_MIN, a
 *       layer surface whose margins are wider than any output, one on
 *       the right edge INT32_MAX wide, a window whose geometry is at
 *       INT32_MIN with a popup, or a framed 25x20 window turned 180
 *       degrees whose geometry ends at its buffer's edge
 *
 * Long-running commands print "ready" once set up and run until killed.
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <poll.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

#include "ext-idle-notify-v1-client-protocol.h"
#include "ext-session-lock-v1-client-protocol.h"
#include "idle-inhibit-unstable-v1-client-protocol.h"
#include "wlr-foreign-toplevel-management-unstable-v1-client-protocol.h"
#include "wlr-layer-shell-unstable-v1-client-protocol.h"
#include "wlr-gamma-control-unstable-v1-client-protocol.h"
#include "wlr-output-management-unstable-v1-client-protocol.h"
#include "wlr-output-power-management-unstable-v1-client-protocol.h"
#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"
#include "waystep-dock-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"
#include "xdg-toplevel-icon-v1-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_subcompositor *subcompositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct wl_output *outputs[8];
static int n_outputs;
static struct zwlr_layer_shell_v1 *layer_shell;
static struct ext_session_lock_manager_v1 *lock_mgr;
static struct ext_idle_notifier_v1 *idle_notifier;
static struct zwp_idle_inhibit_manager_v1 *inhibit_mgr;
static struct zwlr_foreign_toplevel_manager_v1 *toplevel_mgr;
static struct zwlr_output_manager_v1 *output_mgr;
static struct zwlr_virtual_pointer_manager_v1 *vptr_mgr;
static struct zwlr_output_power_manager_v1 *power_mgr;
static struct zwlr_gamma_control_manager_v1 *gamma_mgr;
static struct xdg_wm_base *wm_base;
static struct waystep_dock_manager_v1 *dock_mgr;
static struct xdg_toplevel_icon_manager_v1 *icon_mgr;
static struct zxdg_decoration_manager_v1 *deco_mgr;

static void die(const char *msg)
{
	fprintf(stderr, "wlproto: %s\n", msg);
	exit(1);
}

static void usage(void)
{
	fprintf(stderr, "usage: wlproto panel|lock|idle|inhibit|toplevels|outputs|pointer|power|gamma|popup|dock|hostile ... (see wlproto.c)\n");
	exit(2);
}

static struct wl_buffer *make_buffer(int w, int h, uint32_t colour)
{
	int stride = w * 4, size = stride * h;
	int fd = memfd_create("wlproto", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, size) < 0)
		die("memfd");
	uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (px == MAP_FAILED)
		die("mmap");
	for (int i = 0; i < w * h; i++)
		px[i] = colour;
	munmap(px, size);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
	struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_XRGB8888);
	wl_shm_pool_destroy(pool);
	close(fd);
	return buf;
}

static uint32_t parse_colour(const char *s)
{
	return 0xff000000u | (uint32_t)strtoul(s, NULL, 16);
}

static void global(void *data, struct wl_registry *r, uint32_t name, const char *iface, uint32_t version)
{
	(void)data;
	(void)version;
	if (!strcmp(iface, wl_compositor_interface.name))
		compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
	else if (!strcmp(iface, wl_subcompositor_interface.name))
		subcompositor = wl_registry_bind(r, name, &wl_subcompositor_interface, 1);
	else if (!strcmp(iface, wl_shm_interface.name))
		shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
	else if (!strcmp(iface, wl_seat_interface.name) && !seat)
		seat = wl_registry_bind(r, name, &wl_seat_interface, 1);
	else if (!strcmp(iface, wl_output_interface.name) && n_outputs < 8)
		outputs[n_outputs++] = wl_registry_bind(r, name, &wl_output_interface, 1);
	else if (!strcmp(iface, zwlr_layer_shell_v1_interface.name))
		layer_shell = wl_registry_bind(r, name, &zwlr_layer_shell_v1_interface, 4);
	else if (!strcmp(iface, ext_session_lock_manager_v1_interface.name))
		lock_mgr = wl_registry_bind(r, name, &ext_session_lock_manager_v1_interface, 1);
	else if (!strcmp(iface, ext_idle_notifier_v1_interface.name))
		idle_notifier = wl_registry_bind(r, name, &ext_idle_notifier_v1_interface, 1);
	else if (!strcmp(iface, zwp_idle_inhibit_manager_v1_interface.name))
		inhibit_mgr = wl_registry_bind(r, name, &zwp_idle_inhibit_manager_v1_interface, 1);
	else if (!strcmp(iface, zwlr_foreign_toplevel_manager_v1_interface.name))
		toplevel_mgr = wl_registry_bind(r, name, &zwlr_foreign_toplevel_manager_v1_interface, 1);
	else if (!strcmp(iface, zwlr_output_manager_v1_interface.name))
		output_mgr = wl_registry_bind(r, name, &zwlr_output_manager_v1_interface, 1);
	else if (!strcmp(iface, zwlr_virtual_pointer_manager_v1_interface.name))
		vptr_mgr = wl_registry_bind(r, name, &zwlr_virtual_pointer_manager_v1_interface, 1);
	else if (!strcmp(iface, zwlr_output_power_manager_v1_interface.name))
		power_mgr = wl_registry_bind(r, name, &zwlr_output_power_manager_v1_interface, 1);
	else if (!strcmp(iface, zwlr_gamma_control_manager_v1_interface.name))
		gamma_mgr = wl_registry_bind(r, name, &zwlr_gamma_control_manager_v1_interface, 1);
	else if (!strcmp(iface, xdg_wm_base_interface.name))
		wm_base = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
	else if (!strcmp(iface, waystep_dock_manager_v1_interface.name))
		dock_mgr = wl_registry_bind(r, name, &waystep_dock_manager_v1_interface, 1);
	else if (!strcmp(iface, xdg_toplevel_icon_manager_v1_interface.name))
		icon_mgr = wl_registry_bind(r, name, &xdg_toplevel_icon_manager_v1_interface, 1);
	else if (!strcmp(iface, zxdg_decoration_manager_v1_interface.name))
		deco_mgr = wl_registry_bind(r, name, &zxdg_decoration_manager_v1_interface, 1);
}

static void global_remove(void *data, struct wl_registry *r, uint32_t name)
{
	(void)data;
	(void)r;
	(void)name;
}

static const struct wl_registry_listener registry_listener = { global, global_remove };

/* Events nobody here needs. */
static void ignore(void) {}
#define IGNORE ((void *)ignore)

static void ready(void)
{
	printf("ready\n");
	fflush(stdout);
}

static void run(void)
{
	while (wl_display_dispatch(display) != -1)
		;
	exit(0);
}

/* ---- layer surfaces: panel and inhibit ---- */

struct layer {
	struct wl_surface *surface;
	struct zwlr_layer_surface_v1 *ls;
	uint32_t colour;
	int fixed_w, fixed_h;
};

static void layer_configure(void *data, struct zwlr_layer_surface_v1 *ls, uint32_t serial, uint32_t w, uint32_t h)
{
	struct layer *l = data;
	zwlr_layer_surface_v1_ack_configure(ls, serial);
	if (w == 0)
		w = l->fixed_w;
	if (h == 0)
		h = l->fixed_h;
	wl_surface_attach(l->surface, make_buffer(w, h, l->colour), 0, 0);
	wl_surface_damage(l->surface, 0, 0, w, h);
	wl_surface_commit(l->surface);
}

static void layer_closed(void *data, struct zwlr_layer_surface_v1 *ls)
{
	(void)data;
	(void)ls;
	exit(0);
}

static const struct zwlr_layer_surface_v1_listener layer_listener = { layer_configure, layer_closed };

static struct layer *make_layer(uint32_t layer, uint32_t anchor, int w, int h, int zone, uint32_t colour, uint32_t kbd)
{
	struct layer *l = calloc(1, sizeof *l);
	l->colour = colour;
	l->fixed_w = w;
	l->fixed_h = h;
	l->surface = wl_compositor_create_surface(compositor);
	l->ls = zwlr_layer_shell_v1_get_layer_surface(layer_shell, l->surface, NULL, layer, "wlproto");
	zwlr_layer_surface_v1_add_listener(l->ls, &layer_listener, l);
	zwlr_layer_surface_v1_set_anchor(l->ls, anchor);
	zwlr_layer_surface_v1_set_size(l->ls, w, h);
	zwlr_layer_surface_v1_set_exclusive_zone(l->ls, zone);
	zwlr_layer_surface_v1_set_keyboard_interactivity(l->ls, kbd);
	wl_surface_commit(l->surface);
	return l;
}

static void cmd_panel(int argc, char **argv)
{
	if (argc < 3)
		usage();
	if (!layer_shell)
		die("no layer shell");
	int size = atoi(argv[1]);
	uint32_t T = ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP, B = ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM,
		 L = ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT, R = ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT;
	uint32_t anchor;
	int w = 0, h = 0;
	if (!strcmp(argv[0], "top"))
		anchor = T | L | R, h = size;
	else if (!strcmp(argv[0], "bottom"))
		anchor = B | L | R, h = size;
	else if (!strcmp(argv[0], "left"))
		anchor = L | T | B, w = size;
	else if (!strcmp(argv[0], "right"))
		anchor = R | T | B, w = size;
	else
		usage();
	uint32_t kbd = ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE;
	if (argc > 3 && !strcmp(argv[3], "exclusive"))
		kbd = ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE;
	else if (argc > 3 && !strcmp(argv[3], "ondemand"))
		kbd = ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND;
	make_layer(ZWLR_LAYER_SHELL_V1_LAYER_TOP, anchor, w, h, size, parse_colour(argv[2]), kbd);
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	ready();
	run();
}

static void prompt_enter(void *data, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s, struct wl_array *keys)
{
	(void)data;
	(void)k;
	(void)serial;
	(void)s;
	(void)keys;
	printf("enter\n");
	fflush(stdout);
}

static void prompt_leave(void *data, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s)
{
	(void)data;
	(void)k;
	(void)serial;
	(void)s;
	printf("leave\n");
	fflush(stdout);
}

static void prompt_key(void *data, struct wl_keyboard *k, uint32_t serial, uint32_t time, uint32_t key, uint32_t state)
{
	(void)data;
	(void)k;
	(void)serial;
	(void)time;
	if (state != WL_KEYBOARD_KEY_STATE_PRESSED)
		return;
	printf("key %u\n", key);
	fflush(stdout);
}

static const struct wl_keyboard_listener prompt_keyboard_listener = {
	.keymap = IGNORE, .enter = prompt_enter, .leave = prompt_leave, .key = prompt_key, .modifiers = IGNORE, .repeat_info = IGNORE,
};

static void cmd_prompt(int argc, char **argv)
{
	if (argc < 3)
		usage();
	if (!layer_shell || !seat)
		die("no layer shell or seat");
	wl_keyboard_add_listener(wl_seat_get_keyboard(seat), &prompt_keyboard_listener, NULL);
	make_layer(ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, 0, atoi(argv[0]), atoi(argv[1]), -1, parse_colour(argv[2]),
		   ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE);
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	run();
}

/* ---- a panel's popup ---- */

static void wm_base_ping(void *data, struct xdg_wm_base *b, uint32_t serial)
{
	(void)data;
	xdg_wm_base_pong(b, serial);
}

static const struct xdg_wm_base_listener wm_base_listener = { wm_base_ping };

static struct wl_surface *popup_surface;
static uint32_t popup_colour;
static int popup_w = 100, popup_h = 60;

static void popup_surface_configure(void *data, struct xdg_surface *xs, uint32_t serial)
{
	(void)data;
	xdg_surface_ack_configure(xs, serial);
	wl_surface_attach(popup_surface, make_buffer(popup_w, popup_h, popup_colour), 0, 0);
	wl_surface_damage(popup_surface, 0, 0, popup_w, popup_h);
	wl_surface_commit(popup_surface);
}

static const struct xdg_surface_listener popup_surface_listener = { popup_surface_configure };

static void cmd_popup(int argc, char **argv)
{
	if (argc < 1)
		usage();
	if (!layer_shell || !wm_base)
		die("no layer shell or xdg-shell");
	xdg_wm_base_add_listener(wm_base, &wm_base_listener, NULL);
	popup_colour = parse_colour(argv[0]);
	struct layer *l = make_layer(ZWLR_LAYER_SHELL_V1_LAYER_TOP,
				     ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT |
					     ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT,
				     0, 30, 30, 0xff333333, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	/* Like GTK's popups on a layer surface: no xdg parent, then
	 * get_popup gives it the panel. */
	struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm_base);
	xdg_positioner_set_size(pos, 100, 60);
	xdg_positioner_set_anchor_rect(pos, 10, 0, 1, 30);
	xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_BOTTOM_LEFT);
	xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
	popup_surface = wl_compositor_create_surface(compositor);
	struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(wm_base, popup_surface);
	xdg_surface_add_listener(xs, &popup_surface_listener, NULL);
	struct xdg_popup *popup = xdg_surface_get_popup(xs, NULL, pos);
	zwlr_layer_surface_v1_get_popup(l->ls, popup);
	wl_surface_commit(popup_surface);
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	printf("shown\n");
	fflush(stdout);
	run();
}

/* ---- a dock item ---- */

static struct {
	struct wl_surface *surface;
	struct xdg_toplevel *toplevel;
	struct waystep_dock_item_v1 *item;
	uint32_t colour;
	int w, h, mapped, move, menu;
	double px, py;
	struct wl_surface *menu_surface;
	struct xdg_surface *menu_xs;
	struct xdg_popup *menu_popup;
	struct xdg_surface *dock_xs;
} dock;

static void dock_draw(void)
{
	int stride = dock.w * 4, size = stride * dock.h;
	int fd = memfd_create("wlproto-dock", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, size) < 0)
		die("memfd");
	uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (px == MAP_FAILED)
		die("mmap");
	/* Each square tile with a 2-pixel black edge, so the tiles show. */
	int tile = dock.w < dock.h ? dock.w : dock.h;
	for (int y = 0; y < dock.h; y++)
		for (int x = 0; x < dock.w; x++) {
			int tx = x % tile, ty = y % tile;
			int edge = tx < 2 || ty < 2 || tx >= tile - 2 || ty >= tile - 2;
			px[y * dock.w + x] = edge ? 0xff000000u : dock.colour;
		}
	munmap(px, size);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
	struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, dock.w, dock.h, stride, WL_SHM_FORMAT_XRGB8888);
	wl_shm_pool_destroy(pool);
	close(fd);
	wl_surface_attach(dock.surface, buf, 0, 0);
	wl_surface_damage(dock.surface, 0, 0, dock.w, dock.h);
	wl_surface_commit(dock.surface);
}

static void dock_tile_size(void *data, struct waystep_dock_item_v1 *i, uint32_t size)
{
	(void)data;
	(void)i;
	printf("tile_size %u\n", size);
	fflush(stdout);
}

static void dock_orientation(void *data, struct waystep_dock_item_v1 *i, uint32_t o)
{
	(void)data;
	(void)i;
	printf("orientation %u\n", o);
	fflush(stdout);
}

static const struct waystep_dock_item_v1_listener dock_item_listener = { dock_tile_size, dock_orientation };

static void dock_toplevel_configure(void *data, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states)
{
	(void)data;
	(void)t;
	(void)states;
	printf("configure %dx%d\n", w, h);
	fflush(stdout);
	if (w > 0 && h > 0) {
		dock.w = w;
		dock.h = h;
	}
}

static void dock_surface_configure(void *data, struct xdg_surface *xs, uint32_t serial)
{
	(void)data;
	xdg_surface_ack_configure(xs, serial);
	dock_draw();
	if (!dock.mapped) {
		dock.mapped = 1;
		ready();
	}
}

static const struct xdg_toplevel_listener dock_toplevel_listener = { .configure = dock_toplevel_configure, .close = IGNORE };
static const struct xdg_surface_listener dock_surface_listener = { dock_surface_configure };

static void menu_configure(void *data, struct xdg_popup *p, int32_t x, int32_t y, int32_t w, int32_t h)
{
	(void)data;
	(void)p;
	(void)w;
	(void)h;
	printf("menu %d %d\n", x, y);
	fflush(stdout);
}

static void menu_close(void)
{
	if (!dock.menu_popup)
		return;
	xdg_popup_destroy(dock.menu_popup);
	xdg_surface_destroy(dock.menu_xs);
	wl_surface_destroy(dock.menu_surface);
	dock.menu_popup = NULL;
	printf("closed\n");
	fflush(stdout);
}

static void menu_done(void *data, struct xdg_popup *p)
{
	(void)data;
	(void)p;
	menu_close();
}

static const struct xdg_popup_listener menu_listener = { .configure = menu_configure, .popup_done = menu_done };

static void dock_key(void *data, struct wl_keyboard *k, uint32_t serial, uint32_t time, uint32_t key, uint32_t state)
{
	(void)data;
	(void)k;
	(void)serial;
	(void)time;
	if (state != WL_KEYBOARD_KEY_STATE_PRESSED || !dock.menu_popup)
		return;
	printf("key %u\n", key);
	fflush(stdout);
	if (key == 1) /* KEY_ESC */
		menu_close();
}

static const struct wl_keyboard_listener dock_keyboard_listener = {
	.keymap = IGNORE, .enter = IGNORE, .leave = IGNORE, .key = dock_key, .modifiers = IGNORE, .repeat_info = IGNORE,
};

static void dock_motion(void *data, struct wl_pointer *p, uint32_t time, wl_fixed_t x, wl_fixed_t y)
{
	(void)data;
	(void)p;
	(void)time;
	dock.px = wl_fixed_to_double(x);
	dock.py = wl_fixed_to_double(y);
}

static void dock_enter(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y)
{
	(void)serial;
	(void)s;
	dock_motion(data, p, 0, x, y);
}

static void menu_open(uint32_t serial)
{
	struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm_base);
	xdg_positioner_set_size(pos, 100, 60);
	xdg_positioner_set_anchor_rect(pos, (int)dock.px, (int)dock.py, 1, 1);
	xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_TOP_LEFT);
	xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
	xdg_positioner_set_constraint_adjustment(pos, XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X |
		XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y | XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X |
		XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_Y);
	popup_surface = dock.menu_surface = wl_compositor_create_surface(compositor);
	popup_colour = 0xffffffffu;
	popup_w = 100;
	popup_h = 60;
	dock.menu_xs = xdg_wm_base_get_xdg_surface(wm_base, dock.menu_surface);
	xdg_surface_add_listener(dock.menu_xs, &popup_surface_listener, NULL);
	dock.menu_popup = xdg_surface_get_popup(dock.menu_xs, dock.dock_xs, pos);
	xdg_popup_add_listener(dock.menu_popup, &menu_listener, NULL);
	xdg_popup_grab(dock.menu_popup, seat, serial);
	wl_surface_commit(dock.menu_surface);
	xdg_positioner_destroy(pos);
}

static void dock_button(void *data, struct wl_pointer *p, uint32_t serial, uint32_t time, uint32_t button, uint32_t state)
{
	if (state == WL_POINTER_BUTTON_STATE_PRESSED && dock.menu && button == 0x111 && !dock.menu_popup) {
		menu_open(serial);
		return;
	}
	(void)data;
	(void)p;
	(void)time;
	(void)button;
	if (state == WL_POINTER_BUTTON_STATE_PRESSED && dock.move) {
		xdg_toplevel_move(dock.toplevel, seat, serial);
		printf("move\n");
		fflush(stdout);
	}
}

static const struct wl_pointer_listener dock_pointer_listener = {
	.enter = dock_enter, .leave = IGNORE, .motion = dock_motion, .button = dock_button, .axis = IGNORE,
};

static void cmd_dock(int argc, char **argv)
{
	if (argc < 2)
		usage();
	if (!dock_mgr || !wm_base)
		die("no waystep_dock_manager_v1 or xdg-shell");
	xdg_wm_base_add_listener(wm_base, &wm_base_listener, NULL);
	dock.colour = parse_colour(argv[1]);
	dock.move = argc > 2 && !strcmp(argv[2], "move");
	dock.menu = argc > 2 && !strcmp(argv[2], "menu");
	dock.w = dock.h = 64;
	if (seat)
		wl_pointer_add_listener(wl_seat_get_pointer(seat), &dock_pointer_listener, NULL);
	if (seat)
		wl_keyboard_add_listener(wl_seat_get_keyboard(seat), &dock_keyboard_listener, NULL);
	dock.surface = wl_compositor_create_surface(compositor);
	struct xdg_surface *xs = dock.dock_xs = xdg_wm_base_get_xdg_surface(wm_base, dock.surface);
	xdg_surface_add_listener(xs, &dock_surface_listener, NULL);
	dock.toplevel = xdg_surface_get_toplevel(xs);
	xdg_toplevel_add_listener(dock.toplevel, &dock_toplevel_listener, NULL);
	xdg_toplevel_set_app_id(dock.toplevel, argv[0]);
	dock.item = waystep_dock_manager_v1_get_dock_item(dock_mgr, dock.toplevel);
	waystep_dock_item_v1_add_listener(dock.item, &dock_item_listener, NULL);
	wl_surface_commit(dock.surface);
	struct pollfd fds[2] = { { wl_display_get_fd(display), POLLIN, 0 }, { 0, POLLIN, 0 } };
	char line[64];
	for (;;) {
		wl_display_flush(display);
		if (poll(fds, 2, -1) < 0)
			die("poll");
		if (fds[0].revents & POLLIN && wl_display_dispatch(display) == -1)
			exit(0);
		if (fds[1].revents & (POLLIN | POLLHUP)) {
			if (!fgets(line, sizeof line, stdin)) {
				fds[1].fd = -1;
				continue;
			}
			unsigned n;
			if (sscanf(line, "tiles %u", &n) == 1 && dock.item) {
				waystep_dock_item_v1_set_tile_count(dock.item, n);
				wl_surface_commit(dock.surface);
			} else if (sscanf(line, "icon %u", &n) == 1 && icon_mgr && n > 0) {
				struct xdg_toplevel_icon_v1 *icon = xdg_toplevel_icon_manager_v1_create_icon(icon_mgr);
				xdg_toplevel_icon_v1_add_buffer(icon, make_buffer(n, n, dock.colour), 1);
				xdg_toplevel_icon_manager_v1_set_icon(icon_mgr, dock.toplevel, icon);
				xdg_toplevel_icon_v1_destroy(icon);
			} else if (!strncmp(line, "undock", 6) && dock.item) {
				waystep_dock_item_v1_destroy(dock.item);
				dock.item = NULL;
			} else if (!strncmp(line, "popup", 5)) {
				struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm_base);
				xdg_positioner_set_size(pos, 40, 40);
				xdg_positioner_set_anchor_rect(pos, 0, 0, 1, 1);
				xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_TOP_LEFT);
				xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_LEFT);
				popup_surface = wl_compositor_create_surface(compositor);
				popup_colour = dock.colour;
				popup_w = popup_h = 40;
				struct xdg_surface *pxs = xdg_wm_base_get_xdg_surface(wm_base, popup_surface);
				xdg_surface_add_listener(pxs, &popup_surface_listener, NULL);
				xdg_surface_get_popup(pxs, xs, pos);
				wl_surface_commit(popup_surface);
			}
		}
	}
}

static void cmd_inhibit(void)
{
	if (!layer_shell || !inhibit_mgr)
		die("no layer shell or idle inhibit");
	struct layer *l = make_layer(ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM,
				     ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM | ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT, 1, 1, 0,
				     0xff000000, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
	zwp_idle_inhibit_manager_v1_create_inhibitor(inhibit_mgr, l->surface);
	wl_display_roundtrip(display);
	ready();
	run();
}

/* ---- session lock ---- */

static uint32_t lock_colour;
static int lock_done;

static void lock_surface_configure(void *data, struct ext_session_lock_surface_v1 *ls, uint32_t serial, uint32_t w, uint32_t h)
{
	struct wl_surface *surface = data;
	ext_session_lock_surface_v1_ack_configure(ls, serial);
	wl_surface_attach(surface, make_buffer(w, h, lock_colour), 0, 0);
	wl_surface_damage(surface, 0, 0, w, h);
	wl_surface_commit(surface);
}

static const struct ext_session_lock_surface_v1_listener lock_surface_listener = { lock_surface_configure };

static void lock_locked(void *data, struct ext_session_lock_v1 *lock)
{
	(void)data;
	(void)lock;
	printf("locked\n");
	fflush(stdout);
}

static void lock_finished(void *data, struct ext_session_lock_v1 *lock)
{
	(void)data;
	(void)lock;
	printf("finished\n");
	fflush(stdout);
	lock_done = 1;
}

static const struct ext_session_lock_v1_listener lock_listener = { lock_locked, lock_finished };

static void cmd_lock(int argc, char **argv)
{
	if (argc < 2)
		usage();
	if (!lock_mgr)
		die("no session lock");
	int ms = atoi(argv[0]);
	lock_colour = parse_colour(argv[1]);
	int die_locked = argc > 2 && !strcmp(argv[2], "die");
	struct ext_session_lock_v1 *lock = ext_session_lock_manager_v1_lock(lock_mgr);
	ext_session_lock_v1_add_listener(lock, &lock_listener, NULL);
	for (int i = 0; i < n_outputs; i++) {
		struct wl_surface *s = wl_compositor_create_surface(compositor);
		struct ext_session_lock_surface_v1 *ls = ext_session_lock_v1_get_lock_surface(lock, s, outputs[i]);
		ext_session_lock_surface_v1_add_listener(ls, &lock_surface_listener, s);
	}
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	if (lock_done)
		exit(1);
	ready();
	struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
	nanosleep(&ts, NULL);
	if (die_locked)
		exit(0);
	ext_session_lock_v1_unlock_and_destroy(lock);
	wl_display_roundtrip(display);
	printf("unlocked\n");
	exit(0);
}

/* ---- idle notification ---- */

static void idled(void *data, struct ext_idle_notification_v1 *n)
{
	(void)data;
	(void)n;
	printf("idled\n");
	fflush(stdout);
}

static void resumed(void *data, struct ext_idle_notification_v1 *n)
{
	(void)data;
	(void)n;
	printf("resumed\n");
	fflush(stdout);
}

static const struct ext_idle_notification_v1_listener idle_listener = { idled, resumed };

static void cmd_idle(int argc, char **argv)
{
	if (argc < 1)
		usage();
	if (!idle_notifier || !seat)
		die("no idle notifier");
	struct ext_idle_notification_v1 *n = ext_idle_notifier_v1_get_idle_notification(idle_notifier, atoi(argv[0]), seat);
	ext_idle_notification_v1_add_listener(n, &idle_listener, NULL);
	wl_display_roundtrip(display);
	ready();
	run();
}

/* ---- foreign toplevels ---- */

struct toplevel {
	struct zwlr_foreign_toplevel_handle_v1 *h;
	char title[256], app_id[256], states[128];
	int closed;
};

static struct toplevel toplevels[64];
static int n_toplevels;

static void tl_title(void *data, struct zwlr_foreign_toplevel_handle_v1 *h, const char *t)
{
	(void)h;
	snprintf(((struct toplevel *)data)->title, 256, "%s", t);
}

static void tl_app_id(void *data, struct zwlr_foreign_toplevel_handle_v1 *h, const char *a)
{
	(void)h;
	snprintf(((struct toplevel *)data)->app_id, 256, "%s", a);
}

static void tl_state(void *data, struct zwlr_foreign_toplevel_handle_v1 *h, struct wl_array *st)
{
	(void)h;
	struct toplevel *t = data;
	static const char *names[] = { "maximized", "minimized", "activated", "fullscreen" };
	t->states[0] = 0;
	uint32_t *s;
	wl_array_for_each(s, st) if (*s < 4)
	{
		if (t->states[0])
			strcat(t->states, ",");
		strcat(t->states, names[*s]);
	}
}

static void tl_closed(void *data, struct zwlr_foreign_toplevel_handle_v1 *h)
{
	(void)h;
	((struct toplevel *)data)->closed = 1;
}

static const struct zwlr_foreign_toplevel_handle_v1_listener tl_listener = {
	.title = tl_title,
	.app_id = tl_app_id,
	.output_enter = IGNORE,
	.output_leave = IGNORE,
	.state = tl_state,
	.done = IGNORE,
	.closed = tl_closed,
};

static void tl_new(void *data, struct zwlr_foreign_toplevel_manager_v1 *m, struct zwlr_foreign_toplevel_handle_v1 *h)
{
	(void)data;
	(void)m;
	if (n_toplevels == 64)
		return;
	struct toplevel *t = &toplevels[n_toplevels++];
	t->h = h;
	zwlr_foreign_toplevel_handle_v1_add_listener(h, &tl_listener, t);
}

static const struct zwlr_foreign_toplevel_manager_v1_listener tl_mgr_listener = { tl_new, IGNORE };

static void list_toplevels(void)
{
	for (int i = 0; i < n_toplevels; i++)
		if (!toplevels[i].closed)
			printf("%s|%s|%s\n", toplevels[i].title, toplevels[i].app_id, toplevels[i].states);
}

static void cmd_toplevels(int argc, char **argv)
{
	if (!toplevel_mgr)
		die("no foreign toplevel manager");
	zwlr_foreign_toplevel_manager_v1_add_listener(toplevel_mgr, &tl_mgr_listener, NULL);
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	list_toplevels();
	if (argc < 2)
		exit(0);
	struct toplevel *t = NULL;
	for (int i = 0; i < n_toplevels; i++)
		if (!toplevels[i].closed && !strcmp(toplevels[i].title, argv[1]))
			t = &toplevels[i];
	if (!t)
		die("no such window");
	if (!strcmp(argv[0], "activate"))
		zwlr_foreign_toplevel_handle_v1_activate(t->h, seat);
	else if (!strcmp(argv[0], "close"))
		zwlr_foreign_toplevel_handle_v1_close(t->h);
	else if (!strcmp(argv[0], "minimize"))
		zwlr_foreign_toplevel_handle_v1_set_minimized(t->h);
	else if (!strcmp(argv[0], "unminimize"))
		zwlr_foreign_toplevel_handle_v1_unset_minimized(t->h);
	else if (!strcmp(argv[0], "maximize"))
		zwlr_foreign_toplevel_handle_v1_set_maximized(t->h);
	else
		usage();
	wl_display_roundtrip(display);
	struct timespec ts = { 0, 300 * 1000000L };
	nanosleep(&ts, NULL);
	wl_display_roundtrip(display);
	printf("--\n");
	list_toplevels();
	exit(0);
}

/* ---- output management ---- */

struct head {
	struct zwlr_output_head_v1 *h;
	char name[64];
	int enabled, x, y, w, h_px;
};

static struct head heads[8];
static int n_heads;
static uint32_t serial;
static int config_result = -1;

static void head_name(void *data, struct zwlr_output_head_v1 *h, const char *name)
{
	(void)h;
	snprintf(((struct head *)data)->name, 64, "%s", name);
}

static void head_enabled(void *data, struct zwlr_output_head_v1 *h, int32_t e)
{
	(void)h;
	((struct head *)data)->enabled = e;
}

static void head_position(void *data, struct zwlr_output_head_v1 *h, int32_t x, int32_t y)
{
	(void)h;
	((struct head *)data)->x = x;
	((struct head *)data)->y = y;
}

static void mode_size(void *data, struct zwlr_output_mode_v1 *m, int32_t w, int32_t h)
{
	(void)m;
	((struct head *)data)->w = w;
	((struct head *)data)->h_px = h;
}

static const struct zwlr_output_mode_v1_listener mode_listener = {
	.size = mode_size,
	.refresh = IGNORE,
	.preferred = IGNORE,
	.finished = IGNORE,
};

static void head_mode(void *data, struct zwlr_output_head_v1 *h, struct zwlr_output_mode_v1 *m)
{
	(void)h;
	zwlr_output_mode_v1_add_listener(m, &mode_listener, data);
}

static const struct zwlr_output_head_v1_listener head_listener = {
	.name = head_name,
	.description = IGNORE,
	.physical_size = IGNORE,
	.mode = head_mode,
	.enabled = head_enabled,
	.current_mode = IGNORE,
	.position = head_position,
	.transform = IGNORE,
	.scale = IGNORE,
	.finished = IGNORE,
};

static void om_head(void *data, struct zwlr_output_manager_v1 *m, struct zwlr_output_head_v1 *h)
{
	(void)data;
	(void)m;
	for (int i = 0; i < n_heads; i++)
		if (heads[i].h == h)
			return;
	if (n_heads == 8)
		return;
	heads[n_heads].h = h;
	zwlr_output_head_v1_add_listener(h, &head_listener, &heads[n_heads]);
	n_heads++;
}

static void om_done(void *data, struct zwlr_output_manager_v1 *m, uint32_t s)
{
	(void)data;
	(void)m;
	serial = s;
}

static const struct zwlr_output_manager_v1_listener om_listener = { om_head, om_done, IGNORE };

static void cfg_succeeded(void *data, struct zwlr_output_configuration_v1 *c)
{
	(void)data;
	(void)c;
	config_result = 1;
}

static void cfg_failed(void *data, struct zwlr_output_configuration_v1 *c)
{
	(void)data;
	(void)c;
	config_result = 0;
}

static void cfg_cancelled(void *data, struct zwlr_output_configuration_v1 *c)
{
	(void)data;
	(void)c;
	config_result = 2;
}

static const struct zwlr_output_configuration_v1_listener cfg_listener = { cfg_succeeded, cfg_failed, cfg_cancelled };

static void list_heads(void)
{
	for (int i = 0; i < n_heads; i++)
		printf("%s %s %dx%d+%d+%d\n", heads[i].name, heads[i].enabled ? "on" : "off", heads[i].w, heads[i].h_px,
		       heads[i].x, heads[i].y);
}

static void cmd_outputs(int argc, char **argv)
{
	if (!output_mgr)
		die("no output manager");
	zwlr_output_manager_v1_add_listener(output_mgr, &om_listener, NULL);
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	list_heads();
	if (argc < 2 || n_heads == 0)
		exit(0);
	struct zwlr_output_configuration_v1 *cfg = zwlr_output_manager_v1_create_configuration(output_mgr, serial);
	zwlr_output_configuration_v1_add_listener(cfg, &cfg_listener, NULL);
	struct zwlr_output_configuration_head_v1 *ch = zwlr_output_configuration_v1_enable_head(cfg, heads[0].h);
	zwlr_output_configuration_head_v1_set_position(ch, atoi(argv[0]), atoi(argv[1]));
	if (argc > 2)
		zwlr_output_configuration_head_v1_set_scale(ch, wl_fixed_from_double(atof(argv[2])));
	for (int i = 1; i < n_heads; i++)
		zwlr_output_configuration_v1_enable_head(cfg, heads[i].h);
	zwlr_output_configuration_v1_apply(cfg);
	while (config_result < 0 && wl_display_dispatch(display) != -1)
		;
	printf("%s\n", config_result == 1 ? "succeeded" : config_result == 0 ? "failed" : "cancelled");
	wl_display_roundtrip(display);
	list_heads();
	exit(config_result == 1 ? 0 : 1);
}

/* ---- virtual pointer ---- */

static void cmd_pointer(int argc, char **argv)
{
	if (argc < 2)
		usage();
	if (!vptr_mgr)
		die("no virtual pointer manager");
	struct zwlr_virtual_pointer_v1 *p = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(vptr_mgr, seat);
	wl_display_roundtrip(display);
	zwlr_virtual_pointer_v1_motion(p, 0, wl_fixed_from_int(atoi(argv[0])), wl_fixed_from_int(atoi(argv[1])));
	zwlr_virtual_pointer_v1_frame(p);
	wl_display_roundtrip(display);
	zwlr_virtual_pointer_v1_destroy(p);
	wl_display_roundtrip(display);
	exit(0);
}

/* Linux's BTN_LEFT and BTN_RIGHT. */
#define BTN_LEFT 0x110
#define BTN_RIGHT 0x111

static void cmd_click(int argc, char **argv)
{
	if (argc < 2)
		usage();
	uint32_t button = argc > 2 && !strcmp(argv[2], "right") ? BTN_RIGHT : BTN_LEFT;
	if (!vptr_mgr)
		die("no virtual pointer manager");
	struct zwlr_virtual_pointer_v1 *p = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(vptr_mgr, seat);
	wl_display_roundtrip(display);
	/* The cursor stops at the layout's edge: far up and left puts it at
	 * the top-left corner, then it moves to X Y. */
	zwlr_virtual_pointer_v1_motion(p, 0, wl_fixed_from_int(-100000), wl_fixed_from_int(-100000));
	zwlr_virtual_pointer_v1_frame(p);
	zwlr_virtual_pointer_v1_motion(p, 1, wl_fixed_from_int(atoi(argv[0])), wl_fixed_from_int(atoi(argv[1])));
	zwlr_virtual_pointer_v1_frame(p);
	zwlr_virtual_pointer_v1_button(p, 2, button, WL_POINTER_BUTTON_STATE_PRESSED);
	zwlr_virtual_pointer_v1_frame(p);
	zwlr_virtual_pointer_v1_button(p, 3, button, WL_POINTER_BUTTON_STATE_RELEASED);
	zwlr_virtual_pointer_v1_frame(p);
	wl_display_roundtrip(display);
	zwlr_virtual_pointer_v1_destroy(p);
	wl_display_roundtrip(display);
	exit(0);
}

/* ---- output power and gamma ---- */

/* The last mode reported, or -1 for failed. */
static int power_mode = -2;

static void power_mode_event(void *data, struct zwlr_output_power_v1 *p, uint32_t mode)
{
	(void)data;
	(void)p;
	power_mode = mode;
}

static void power_failed(void *data, struct zwlr_output_power_v1 *p)
{
	(void)data;
	(void)p;
	power_mode = -1;
}

static const struct zwlr_output_power_v1_listener power_listener = { power_mode_event, power_failed };

static void cmd_power(int argc, char **argv)
{
	if (argc < 1 || (strcmp(argv[0], "on") && strcmp(argv[0], "off")))
		usage();
	if (!power_mgr || n_outputs == 0)
		die("no output power manager");
	struct zwlr_output_power_v1 *p = zwlr_output_power_manager_v1_get_output_power(power_mgr, outputs[0]);
	zwlr_output_power_v1_add_listener(p, &power_listener, NULL);
	wl_display_roundtrip(display);
	zwlr_output_power_v1_set_mode(p, strcmp(argv[0], "on") ? ZWLR_OUTPUT_POWER_V1_MODE_OFF : ZWLR_OUTPUT_POWER_V1_MODE_ON);
	wl_display_roundtrip(display);
	printf("%s\n", power_mode == ZWLR_OUTPUT_POWER_V1_MODE_ON ? "on" : power_mode == ZWLR_OUTPUT_POWER_V1_MODE_OFF ? "off" : "failed");
	exit(0);
}

static uint32_t gamma_size;
static int gamma_failed;

static void gamma_size_event(void *data, struct zwlr_gamma_control_v1 *g, uint32_t size)
{
	(void)data;
	(void)g;
	gamma_size = size;
}

static void gamma_failed_event(void *data, struct zwlr_gamma_control_v1 *g)
{
	(void)data;
	(void)g;
	gamma_failed = 1;
}

static const struct zwlr_gamma_control_v1_listener gamma_listener = { gamma_size_event, gamma_failed_event };

static void cmd_gamma(void)
{
	if (!gamma_mgr || n_outputs == 0)
		die("no gamma control manager");
	struct zwlr_gamma_control_v1 *g = zwlr_gamma_control_manager_v1_get_gamma_control(gamma_mgr, outputs[0]);
	zwlr_gamma_control_v1_add_listener(g, &gamma_listener, NULL);
	wl_display_roundtrip(display);
	if (!gamma_failed && gamma_size > 0) {
		size_t size = 3 * gamma_size * sizeof(uint16_t);
		int fd = memfd_create("wlproto-gamma", MFD_CLOEXEC);
		if (fd < 0 || ftruncate(fd, size) < 0)
			die("memfd");
		uint16_t *ramp = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (ramp == MAP_FAILED)
			die("mmap");
		for (uint32_t c = 0; c < 3; c++)
			for (uint32_t i = 0; i < gamma_size; i++)
				ramp[c * gamma_size + i] = gamma_size > 1 ? i * 0xffff / (gamma_size - 1) : 0xffff;
		munmap(ramp, size);
		zwlr_gamma_control_v1_set_gamma(g, fd);
		close(fd);
		wl_display_roundtrip(display);
	}
	printf("%s\n", gamma_failed || gamma_size == 0 ? "failed" : "set");
	exit(0);
}

/* ---- hostile: values wlroots accepts that sums of overflow ---- */

static int hostile_w = 100, hostile_h = 80;

static void hostile_surface_configure(void *data, struct xdg_surface *xs, uint32_t serial)
{
	struct wl_surface *s = data;
	xdg_surface_ack_configure(xs, serial);
	wl_surface_attach(s, make_buffer(hostile_w, hostile_h, 0xff804020), 0, 0);
	wl_surface_damage(s, 0, 0, hostile_w, hostile_h);
	wl_surface_commit(s);
}

static const struct xdg_surface_listener hostile_surface_listener = { hostile_surface_configure };

/* A 10x10 subsurface of `parent` at x, y. */
static void hostile_subsurface(struct wl_surface *parent, int32_t x, int32_t y)
{
	struct wl_surface *s = wl_compositor_create_surface(compositor);
	struct wl_subsurface *sub = wl_subcompositor_get_subsurface(subcompositor, s, parent);
	wl_subsurface_set_position(sub, x, y);
	wl_surface_attach(s, make_buffer(10, 10, 0xffffffff), 0, 0);
	wl_surface_commit(s);
}

static void cmd_hostile(int argc, char **argv)
{
	if (argc < 1)
		usage();
	if (!wm_base || !subcompositor)
		die("no xdg-shell or subcompositor");
	xdg_wm_base_add_listener(wm_base, &wm_base_listener, NULL);
	if (!strcmp(argv[0], "margins")) {
		if (!layer_shell)
			die("no layer shell");
		uint32_t T = ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP, L = ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT,
			 R = ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT;
		struct layer *l = make_layer(ZWLR_LAYER_SHELL_V1_LAYER_TOP, T | L | R, 0, 20, 0, 0xff204080,
					     ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
		zwlr_layer_surface_v1_set_margin(l->ls, 0, 5000, 0, 5000);
		wl_surface_commit(l->surface);
		wl_display_roundtrip(display);
		zwlr_layer_surface_v1_set_margin(l->ls, 0, INT32_MAX, 0, INT32_MAX);
		wl_surface_commit(l->surface);
	} else if (!strcmp(argv[0], "layer-size")) {
		if (!layer_shell)
			die("no layer shell");
		struct layer *l = make_layer(ZWLR_LAYER_SHELL_V1_LAYER_TOP, ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT, INT32_MAX,
					     10, 0, 0xff204080, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
		zwlr_layer_surface_v1_set_margin(l->ls, 0, 2000, 0, 0);
		wl_surface_commit(l->surface);
	} else {
		int geometry = !strcmp(argv[0], "geometry"), transform = !strcmp(argv[0], "transform");
		if (!geometry && !transform && strcmp(argv[0], "subsurface"))
			usage();
		struct wl_surface *s = wl_compositor_create_surface(compositor);
		struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(wm_base, s);
		xdg_surface_add_listener(xs, &hostile_surface_listener, s);
		struct xdg_toplevel *t = xdg_surface_get_toplevel(xs);
		xdg_toplevel_set_title(t, "hostile");
		if (geometry)
			xdg_surface_set_window_geometry(xs, INT32_MIN, 0, 100, 100);
		if (transform) {
			if (!deco_mgr)
				die("no xdg-decoration");
			struct zxdg_toplevel_decoration_v1 *d = zxdg_decoration_manager_v1_get_toplevel_decoration(deco_mgr, t);
			zxdg_toplevel_decoration_v1_set_mode(d, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
			hostile_w = 25;
			hostile_h = 20;
			xdg_surface_set_window_geometry(xs, 11, 0, 14, 20);
			wl_surface_set_buffer_transform(s, WL_OUTPUT_TRANSFORM_180);
		}
		wl_surface_commit(s);
		wl_display_roundtrip(display);
		wl_display_roundtrip(display);
		if (!strcmp(argv[0], "subsurface")) {
			hostile_subsurface(s, INT32_MAX, INT32_MAX);
			hostile_subsurface(s, INT32_MIN, INT32_MIN);
			wl_surface_commit(s);
		} else if (geometry) {
			struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm_base);
			xdg_positioner_set_size(pos, 40, 40);
			xdg_positioner_set_anchor_rect(pos, 0, 0, 1, 1);
			popup_surface = wl_compositor_create_surface(compositor);
			popup_colour = 0xff208040;
			popup_w = popup_h = 40;
			struct xdg_surface *pxs = xdg_wm_base_get_xdg_surface(wm_base, popup_surface);
			xdg_surface_add_listener(pxs, &popup_surface_listener, NULL);
			xdg_surface_get_popup(pxs, xs, pos);
			wl_surface_commit(popup_surface);
		}
	}
	wl_display_roundtrip(display);
	wl_display_roundtrip(display);
	ready();
	run();
}

int main(int argc, char **argv)
{
	if (argc < 2)
		usage();
	display = wl_display_connect(NULL);
	if (!display)
		die("cannot connect to the Wayland display");
	struct wl_registry *r = wl_display_get_registry(display);
	wl_registry_add_listener(r, &registry_listener, NULL);
	wl_display_roundtrip(display);
	if (!compositor || !shm)
		die("no compositor or shm");
	const char *cmd = argv[1];
	argc -= 2;
	argv += 2;
	if (!strcmp(cmd, "panel"))
		cmd_panel(argc, argv);
	else if (!strcmp(cmd, "prompt"))
		cmd_prompt(argc, argv);
	else if (!strcmp(cmd, "lock"))
		cmd_lock(argc, argv);
	else if (!strcmp(cmd, "idle"))
		cmd_idle(argc, argv);
	else if (!strcmp(cmd, "inhibit"))
		cmd_inhibit();
	else if (!strcmp(cmd, "toplevels"))
		cmd_toplevels(argc, argv);
	else if (!strcmp(cmd, "outputs"))
		cmd_outputs(argc, argv);
	else if (!strcmp(cmd, "pointer"))
		cmd_pointer(argc, argv);
	else if (!strcmp(cmd, "click"))
		cmd_click(argc, argv);
	else if (!strcmp(cmd, "power"))
		cmd_power(argc, argv);
	else if (!strcmp(cmd, "gamma"))
		cmd_gamma();
	else if (!strcmp(cmd, "popup"))
		cmd_popup(argc, argv);
	else if (!strcmp(cmd, "dock"))
		cmd_dock(argc, argv);
	else if (!strcmp(cmd, "hostile"))
		cmd_hostile(argc, argv);
	usage();
}
