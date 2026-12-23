/*
 * wlsolid: a Wayland client that maps solid-colour xdg toplevels, the
 * counterpart of xsolid for waystep.
 *
 * Usage: wlsolid [-g WxH[+X+Y]] [-t TITLE] [-c RRGGBB] [-n COUNT]
 *                [-i normal|iconic] [-a APP_ID] [-k] [-T WxH] [-I SIZES] [-A]
 *                [-M MARGIN] [-C] [-m] [-Z WxH] [-F WxH] [-U]
 *
 * Asks for server-side decorations. The position and -i are accepted for
 * compatibility with xsolid and ignored (xdg-shell cannot express them).
 * The app_id is set only with -a. A 0x0 configure keeps the current size.
 * With -k, each button press a window gets inverts its colour, as xsolid
 * -k does. -T WxH also maps a toplevel "Transient" whose parent is the
 * first window, once that one is mapped, as xsolid -T does. -I sets an
 * xdg-toplevel-icon-v1 icon with a buffer for each
 * comma-separated size N (or NxN), each xsolid -I's test pattern; with
 * -A it does not, leaving the icon to the app_id's desktop entry.
 * -M N draws a red margin N pixels wide around each window and sets the
 * window geometry to the inside, as clients that draw their own shadows
 * do; sizes stay window geometry sizes. -C does not ask for server-side
 * decorations (the client leaves the choice to the compositor).
 * With -m, a button press asks for the window to be minimized
 * (xdg_toplevel.set_minimized), as a client-side minimize button does.
 * -D makes the -T transient, and the -P windows, modal dialogs
 * (xdg-dialog-v1). -S inhibits the compositor's shortcuts on each window
 * and prints "shortcuts active" and "shortcuts inactive" as the
 * inhibitor changes. -E exports the first window (xdg-foreign-v2) and
 * prints "handle HANDLE"; -P HANDLE makes the windows children of the
 * window exported as HANDLE, as a portal's dialogs are. -L MS waits MS
 * milliseconds before taking each new size, as a slow program does.
 * -Z WxH sets each window's minimum size, as any int32 values. -F WxH
 * sets both its minimum and maximum size, so it cannot be resized.
 * -U reads lines from stdin: "undecorate" destroys each window's
 * xdg-decoration, as a client that starts drawing its own frame does, and
 * "fullscreen" asks for each window to be made fullscreen.
 * Runs until the compositor closes every window.
 */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <poll.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>

#include "keyboard-shortcuts-inhibit-unstable-v1-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"
#include "xdg-dialog-v1-client-protocol.h"
#include "xdg-foreign-unstable-v2-client-protocol.h"
#include "xdg-shell-client-protocol.h"
#include "xdg-toplevel-icon-v1-client-protocol.h"

struct win {
	struct wl_surface *surface;
	struct xdg_surface *xdg;
	struct xdg_toplevel *toplevel;
	struct wl_buffer *buffer;
	struct zxdg_toplevel_decoration_v1 *deco;
	int width, height, pending_w, pending_h;
	int open;
	uint32_t colour;
};

static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct xdg_wm_base *wm_base;
static struct zxdg_decoration_manager_v1 *deco_mgr;
static struct xdg_toplevel_icon_manager_v1 *icon_mgr;
static struct zwp_keyboard_shortcuts_inhibit_manager_v1 *shortcuts_mgr;
static struct zxdg_exporter_v2 *exporter;
static struct zxdg_importer_v2 *importer;
static struct xdg_wm_dialog_v1 *dialog_mgr;
static struct wl_seat *seat;
static struct win *pointer_win;
static struct win *wins;
static int win_count;
static uint32_t colour = 0xffffffff;
static int open_count;
/* -M: the margin around the window geometry. */
static int margin;
/* -m: a press minimizes the window instead of inverting it. */
static int minimize_on_press;
/* -L: how long each new size takes. */
static int latency_ms;
static int min_w, min_h;
static int max_w, max_h;

static void usage(void)
{
	fprintf(stderr, "usage: wlsolid [-g WxH[+X+Y]] [-t TITLE] [-c RRGGBB] [-n COUNT] [-i normal|iconic] [-a APP_ID] [-k]\n"
			"               [-T WxH] [-I SIZES] [-A] [-M MARGIN] [-C] [-m] [-D] [-S] [-E] [-P HANDLE] [-L MS] [-Z WxH] [-F WxH] [-U]\n");
	exit(2);
}

/* xsolid's icon_pixel(), pattern 0. */
static uint32_t icon_pixel(int x, int y, int w, int h)
{
	if (x < 2 || y < 2 || x >= w - 2 || y >= h - 2)
		return 0;
	uint32_t r = w > 1 ? (uint32_t)x * 255 / (w - 1) : 0;
	uint32_t g = h > 1 ? (uint32_t)y * 255 / (h - 1) : 0;
	uint32_t b = (uint32_t)(w * 3 + h) & 0xff;
	return 0xff000000u | r << 16 | g << 8 | b;
}

static struct wl_buffer *make_buffer_with(int w, int h, uint32_t colour, int icon);

/* A window's buffer: its size plus the -M margin, which the window
 * geometry leaves out. */
static struct wl_buffer *make_buffer(int w, int h, uint32_t colour)
{
	return make_buffer_with(w + 2 * margin, h + 2 * margin, colour, 0);
}

static void attach(struct win *win)
{
	wl_surface_attach(win->surface, win->buffer, 0, 0);
	wl_surface_damage_buffer(win->surface, 0, 0, win->width + 2 * margin, win->height + 2 * margin);
	if (margin)
		xdg_surface_set_window_geometry(win->xdg, margin, margin, win->width, win->height);
	wl_surface_commit(win->surface);
}

/* -I: the icon, with a buffer per size. */
static struct xdg_toplevel_icon_v1 *make_icon(const char *spec)
{
	struct xdg_toplevel_icon_v1 *icon = xdg_toplevel_icon_manager_v1_create_icon(icon_mgr);
	char *s = strdup(spec), *save = NULL;
	for (char *tok = strtok_r(s, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
		int w, h;
		if (sscanf(tok, "%dx%d", &w, &h) != 2) {
			if (sscanf(tok, "%d", &w) != 1)
				usage();
			h = w;
		}
		if (w < 1 || w != h)
			usage();
		xdg_toplevel_icon_v1_add_buffer(icon, make_buffer_with(w, h, 0, 1), 1);
	}
	free(s);
	return icon;
}

static struct wl_buffer *make_buffer_with(int w, int h, uint32_t colour, int icon)
{
	int stride = w * 4, size = stride * h;
	int fd = memfd_create("wlsolid", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, size) < 0) {
		perror("wlsolid: memfd");
		exit(1);
	}
	uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (px == MAP_FAILED) {
		perror("wlsolid: mmap");
		exit(1);
	}
	for (int i = 0; i < w * h; i++) {
		int x = i % w, y = i / w;
		int in = icon || (x >= margin && y >= margin && x < w - margin && y < h - margin);
		px[i] = icon ? icon_pixel(x, y, w, h) : in ? colour : 0xffff0000u;
	}
	munmap(px, size);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
	struct wl_buffer *buf =
		wl_shm_pool_create_buffer(pool, 0, w, h, stride, icon ? WL_SHM_FORMAT_ARGB8888 : WL_SHM_FORMAT_XRGB8888);
	wl_shm_pool_destroy(pool);
	close(fd);
	return buf;
}

static void xdg_surface_configure(void *data, struct xdg_surface *xdg, uint32_t serial)
{
	struct win *win = data;
	int resize = win->pending_w > 0 && win->pending_h > 0 &&
		     (win->pending_w != win->width || win->pending_h != win->height || !win->buffer);
	if (resize && win->buffer && latency_ms > 0)
		usleep((useconds_t)latency_ms * 1000);
	xdg_surface_ack_configure(xdg, serial);
	if (resize) {
		win->width = win->pending_w;
		win->height = win->pending_h;
		if (win->buffer)
			wl_buffer_destroy(win->buffer);
		win->buffer = NULL;
	}
	if (!win->buffer)
		win->buffer = make_buffer(win->width, win->height, win->colour);
	attach(win);
}

static const struct xdg_surface_listener xdg_surface_listener = { .configure = xdg_surface_configure };

static void toplevel_configure(void *data, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states)
{
	(void)t;
	(void)states;
	struct win *win = data;
	win->pending_w = w > 0 ? w : win->width;
	win->pending_h = h > 0 ? h : win->height;
}

static void toplevel_close(void *data, struct xdg_toplevel *t)
{
	struct win *win = data;
	if (!win->open)
		return;
	win->open = 0;
	xdg_toplevel_destroy(t);
	xdg_surface_destroy(win->xdg);
	wl_surface_destroy(win->surface);
	open_count--;
}

static void toplevel_bounds(void *data, struct xdg_toplevel *t, int32_t w, int32_t h)
{
	(void)data, (void)t, (void)w, (void)h;
}

static void toplevel_caps(void *data, struct xdg_toplevel *t, struct wl_array *caps)
{
	(void)data, (void)t, (void)caps;
}

static const struct xdg_toplevel_listener toplevel_listener = {
	.configure = toplevel_configure,
	.close = toplevel_close,
	.configure_bounds = toplevel_bounds,
	.wm_capabilities = toplevel_caps,
};

static void wm_base_ping(void *data, struct xdg_wm_base *base, uint32_t serial)
{
	(void)data;
	xdg_wm_base_pong(base, serial);
}

static const struct xdg_wm_base_listener wm_base_listener = { .ping = wm_base_ping };

static struct win *win_for(struct wl_surface *surface)
{
	for (int n = 0; n < win_count; n++)
		if (wins[n].open && wins[n].surface == surface)
			return &wins[n];
	return NULL;
}

static void pointer_enter(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *surface,
			  wl_fixed_t x, wl_fixed_t y)
{
	(void)data, (void)p, (void)serial, (void)x, (void)y;
	pointer_win = win_for(surface);
}

static void pointer_leave(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *surface)
{
	(void)data, (void)p, (void)serial, (void)surface;
	pointer_win = NULL;
}

static void pointer_motion(void *data, struct wl_pointer *p, uint32_t time, wl_fixed_t x, wl_fixed_t y)
{
	(void)data, (void)p, (void)time, (void)x, (void)y;
}

static void pointer_button(void *data, struct wl_pointer *p, uint32_t serial, uint32_t time, uint32_t button,
			   uint32_t state)
{
	(void)data, (void)p, (void)serial, (void)time, (void)button;
	struct win *win = pointer_win;
	if (state != WL_POINTER_BUTTON_STATE_PRESSED || !win || !win->open)
		return;
	if (minimize_on_press) {
		xdg_toplevel_set_minimized(win->toplevel);
		return;
	}
	win->colour ^= 0x00ffffff;
	if (win->buffer)
		wl_buffer_destroy(win->buffer);
	win->buffer = make_buffer(win->width, win->height, win->colour);
	attach(win);
}

static void pointer_axis(void *data, struct wl_pointer *p, uint32_t time, uint32_t axis, wl_fixed_t value)
{
	(void)data, (void)p, (void)time, (void)axis, (void)value;
}

static const struct wl_pointer_listener pointer_listener = {
	.enter = pointer_enter,
	.leave = pointer_leave,
	.motion = pointer_motion,
	.button = pointer_button,
	.axis = pointer_axis,
};

static void global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t version)
{
	(void)data;
	if (!strcmp(iface, wl_compositor_interface.name))
		compositor = wl_registry_bind(reg, name, &wl_compositor_interface, 4);
	else if (!strcmp(iface, wl_shm_interface.name))
		shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
	else if (!strcmp(iface, xdg_wm_base_interface.name)) {
		wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, version < 5 ? version : 5);
		xdg_wm_base_add_listener(wm_base, &wm_base_listener, NULL);
	} else if (!strcmp(iface, wl_seat_interface.name))
		seat = wl_registry_bind(reg, name, &wl_seat_interface, 1);
	else if (!strcmp(iface, zxdg_decoration_manager_v1_interface.name))
		deco_mgr = wl_registry_bind(reg, name, &zxdg_decoration_manager_v1_interface, 1);
	else if (!strcmp(iface, xdg_toplevel_icon_manager_v1_interface.name))
		icon_mgr = wl_registry_bind(reg, name, &xdg_toplevel_icon_manager_v1_interface, 1);
	else if (!strcmp(iface, zwp_keyboard_shortcuts_inhibit_manager_v1_interface.name))
		shortcuts_mgr = wl_registry_bind(reg, name, &zwp_keyboard_shortcuts_inhibit_manager_v1_interface, 1);
	else if (!strcmp(iface, zxdg_exporter_v2_interface.name))
		exporter = wl_registry_bind(reg, name, &zxdg_exporter_v2_interface, 1);
	else if (!strcmp(iface, zxdg_importer_v2_interface.name))
		importer = wl_registry_bind(reg, name, &zxdg_importer_v2_interface, 1);
	else if (!strcmp(iface, xdg_wm_dialog_v1_interface.name))
		dialog_mgr = wl_registry_bind(reg, name, &xdg_wm_dialog_v1_interface, 1);
}

static void say(const char *what, const char *arg)
{
	printf("%s%s%s\n", what, arg ? " " : "", arg ? arg : "");
	fflush(stdout);
}

static void inhibitor_active(void *data, struct zwp_keyboard_shortcuts_inhibitor_v1 *i)
{
	(void)data, (void)i;
	say("shortcuts active", NULL);
}

static void inhibitor_inactive(void *data, struct zwp_keyboard_shortcuts_inhibitor_v1 *i)
{
	(void)data, (void)i;
	say("shortcuts inactive", NULL);
}

static const struct zwp_keyboard_shortcuts_inhibitor_v1_listener inhibitor_listener = {
	.active = inhibitor_active,
	.inactive = inhibitor_inactive,
};

static void exported_handle(void *data, struct zxdg_exported_v2 *e, const char *handle)
{
	(void)data, (void)e;
	say("handle", handle);
}

static const struct zxdg_exported_v2_listener exported_listener = { .handle = exported_handle };

static void imported_destroyed(void *data, struct zxdg_imported_v2 *i)
{
	(void)data, (void)i;
	say("import destroyed", NULL);
}

static const struct zxdg_imported_v2_listener imported_listener = { .destroyed = imported_destroyed };

static void global_remove(void *data, struct wl_registry *reg, uint32_t name)
{
	(void)data, (void)reg, (void)name;
}

static const struct wl_registry_listener registry_listener = { .global = global, .global_remove = global_remove };

int main(int argc, char **argv)
{
	int w = 300, h = 200, count = 1;
	const char *title = "xsolid", *app_id = NULL;
	int clicks = 0, tw = 0, th = 0, desktop_icon = 0, ssd = 1;
	int modal = 0, inhibit = 0, export = 0, commands = 0;
	const char *icon_spec = NULL, *parent_handle = NULL;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-k")) {
			clicks = 1;
			continue;
		}
		if (!strcmp(argv[i], "-m")) {
			clicks = minimize_on_press = 1;
			continue;
		}
		if (!strcmp(argv[i], "-C")) {
			ssd = 0;
			continue;
		}
		if (!strcmp(argv[i], "-A")) {
			desktop_icon = 1;
			continue;
		}
		if (!strcmp(argv[i], "-D")) {
			modal = 1;
			continue;
		}
		if (!strcmp(argv[i], "-S")) {
			inhibit = 1;
			continue;
		}
		if (!strcmp(argv[i], "-E")) {
			export = 1;
			continue;
		}
		if (!strcmp(argv[i], "-U")) {
			commands = 1;
			continue;
		}
		if (i + 1 >= argc)
			usage();
		if (!strcmp(argv[i], "-g")) {
			if (sscanf(argv[++i], "%dx%d", &w, &h) != 2 || w < 1 || h < 1)
				usage();
		} else if (!strcmp(argv[i], "-t"))
			title = argv[++i];
		else if (!strcmp(argv[i], "-c")) {
			char *end;
			unsigned long rgb = strtoul(argv[++i], &end, 16);
			if (*end || strlen(argv[i]) != 6)
				usage();
			colour = 0xff000000u | (uint32_t)rgb;
		} else if (!strcmp(argv[i], "-n")) {
			count = atoi(argv[++i]);
			if (count < 1)
				usage();
		} else if (!strcmp(argv[i], "-i")) {
			i++;
			if (strcmp(argv[i], "normal") && strcmp(argv[i], "iconic"))
				usage();
		} else if (!strcmp(argv[i], "-a"))
			app_id = argv[++i];
		else if (!strcmp(argv[i], "-T")) {
			if (sscanf(argv[++i], "%dx%d", &tw, &th) != 2 || tw < 1 || th < 1)
				usage();
		} else if (!strcmp(argv[i], "-I"))
			icon_spec = argv[++i];
		else if (!strcmp(argv[i], "-L")) {
			latency_ms = atoi(argv[++i]);
			if (latency_ms < 0)
				usage();
		} else if (!strcmp(argv[i], "-M")) {
			margin = atoi(argv[++i]);
			if (margin < 0)
				usage();
		} else if (!strcmp(argv[i], "-P"))
			parent_handle = argv[++i];
		else if (!strcmp(argv[i], "-Z")) {
			if (sscanf(argv[++i], "%dx%d", &min_w, &min_h) != 2)
				usage();
		} else if (!strcmp(argv[i], "-F")) {
			if (sscanf(argv[++i], "%dx%d", &max_w, &max_h) != 2)
				usage();
			min_w = max_w;
			min_h = max_h;
		}
		else
			usage();
	}

	struct wl_display *dpy = wl_display_connect(NULL);
	if (!dpy) {
		fprintf(stderr, "wlsolid: cannot connect to the Wayland display\n");
		return 1;
	}
	struct wl_registry *reg = wl_display_get_registry(dpy);
	wl_registry_add_listener(reg, &registry_listener, NULL);
	wl_display_roundtrip(dpy);
	if (!compositor || !shm || !wm_base) {
		fprintf(stderr, "wlsolid: compositor lacks wl_compositor, wl_shm or xdg_wm_base\n");
		return 1;
	}
	if ((modal && !dialog_mgr) || (inhibit && (!shortcuts_mgr || !seat)) || (export && !exporter) ||
	    (parent_handle && !importer)) {
		fprintf(stderr, "wlsolid: compositor lacks a protocol -D, -S, -E or -P needs\n");
		return 1;
	}

	if (clicks && seat)
		wl_pointer_add_listener(wl_seat_get_pointer(seat), &pointer_listener, NULL);
	int total = count + (tw ? 1 : 0);
	wins = calloc(total, sizeof *wins);
	win_count = total;
	for (int n = 0; n < total; n++) {
		struct win *win = &wins[n];
		int tr = tw && n == count;
		if (tr) {
			/* The owner maps first, so the transient finds it managed. */
			wl_display_roundtrip(dpy);
			wl_display_roundtrip(dpy);
		}
		win->colour = colour;
		win->width = tr ? tw : w;
		win->height = tr ? th : h;
		win->open = 1;
		win->surface = wl_compositor_create_surface(compositor);
		win->xdg = xdg_wm_base_get_xdg_surface(wm_base, win->surface);
		xdg_surface_add_listener(win->xdg, &xdg_surface_listener, win);
		win->toplevel = xdg_surface_get_toplevel(win->xdg);
		xdg_toplevel_add_listener(win->toplevel, &toplevel_listener, win);
		xdg_toplevel_set_title(win->toplevel, tr ? "Transient" : title);
		if (min_w || min_h)
			xdg_toplevel_set_min_size(win->toplevel, min_w, min_h);
		if (max_w || max_h)
			xdg_toplevel_set_max_size(win->toplevel, max_w, max_h);
		if (tr)
			xdg_toplevel_set_parent(win->toplevel, wins[0].toplevel);
		if (parent_handle && importer) {
			struct zxdg_imported_v2 *imp = zxdg_importer_v2_import_toplevel(importer, parent_handle);
			zxdg_imported_v2_add_listener(imp, &imported_listener, NULL);
			zxdg_imported_v2_set_parent_of(imp, win->surface);
		}
		if (modal && dialog_mgr && (tr || parent_handle))
			xdg_dialog_v1_set_modal(xdg_wm_dialog_v1_get_xdg_dialog(dialog_mgr, win->toplevel));
		if (inhibit && shortcuts_mgr && seat) {
			struct zwp_keyboard_shortcuts_inhibitor_v1 *inh =
				zwp_keyboard_shortcuts_inhibit_manager_v1_inhibit_shortcuts(shortcuts_mgr, win->surface, seat);
			zwp_keyboard_shortcuts_inhibitor_v1_add_listener(inh, &inhibitor_listener, NULL);
		}
		if (export && exporter && n == 0)
			zxdg_exported_v2_add_listener(zxdg_exporter_v2_export_toplevel(exporter, win->surface),
						      &exported_listener, NULL);
		if (app_id)
			xdg_toplevel_set_app_id(win->toplevel, app_id);
		if (icon_spec && !desktop_icon && icon_mgr) {
			struct xdg_toplevel_icon_v1 *icon = make_icon(icon_spec);
			xdg_toplevel_icon_manager_v1_set_icon(icon_mgr, win->toplevel, icon);
			xdg_toplevel_icon_v1_destroy(icon);
		}
		if (deco_mgr && ssd) {
			win->deco = zxdg_decoration_manager_v1_get_toplevel_decoration(deco_mgr, win->toplevel);
			zxdg_toplevel_decoration_v1_set_mode(win->deco, ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
		}
		wl_surface_commit(win->surface);
		open_count++;
	}

	struct pollfd fds[2] = { { wl_display_get_fd(dpy), POLLIN, 0 }, { commands ? 0 : -1, POLLIN, 0 } };
	char line[64];
	while (open_count > 0) {
		if (wl_display_dispatch_pending(dpy) == -1)
			break;
		wl_display_flush(dpy);
		if (poll(fds, 2, -1) < 0)
			break;
		if (fds[0].revents && wl_display_dispatch(dpy) == -1)
			break;
		if (!(fds[1].revents & (POLLIN | POLLHUP)))
			continue;
		if (!fgets(line, sizeof line, stdin)) {
			fds[1].fd = -1;
			continue;
		}
		for (int i = 0; i < win_count; i++) {
			struct win *win = &wins[i];
			if (!strncmp(line, "undecorate", 10) && win->deco) {
				zxdg_toplevel_decoration_v1_destroy(win->deco);
				win->deco = NULL;
			} else if (!strncmp(line, "fullscreen", 10) && win->open)
				xdg_toplevel_set_fullscreen(win->toplevel, NULL);
		}
	}
	wl_display_disconnect(dpy);
	return 0;
}
