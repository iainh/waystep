/*
 * wlime: clients for testing waystep's input method relay and system bell.
 *
 * Usage: wlime app TITLE [CX CY]
 *        wlime im [POPUP_WxH]
 *        wlime bell
 *
 * app maps a white 300x150 toplevel with a text field: once it has the
 * keyboard it enables text-input-v3 with the surrounding text "hello
 * world", cursor 5, and a 2x18 text cursor at CX,CY (default 40,60),
 * drawn black. It prints "enter", "leave", "key CODE STATE" for keys it
 * receives, and "done preedit=P commit=C delete=B,A" for each text input
 * done. SIGUSR1 rings the system bell for its surface, SIGUSR2 for none.
 *
 * im is an input method: on activation it grabs the keyboard and shows a
 * blue popup (default 160x60). Letters a to z extend the preedit; Return
 * commits "IME:" and the preedit; BackSpace with no preedit deletes one
 * byte before the cursor. It prints "activate", "deactivate",
 * "surrounding TEXT CURSOR ANCHOR", "content HINT PURPOSE",
 * "rect X Y W H" for the popup's text input rectangle, "key CODE" for
 * grabbed key presses, and "unavailable".
 *
 * bell rings the system bell without a surface and exits.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>

#include "input-method-unstable-v2-client-protocol.h"
#include "text-input-unstable-v3-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"
#include "xdg-system-bell-v1-client-protocol.h"

static struct wl_display *display;
static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm_base;
static struct zxdg_decoration_manager_v1 *deco_mgr;
static struct zwp_text_input_manager_v3 *ti_mgr;
static struct zwp_input_method_manager_v2 *im_mgr;
static struct xdg_system_bell_v1 *bell;

static void say(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void say(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	putchar('\n');
	fflush(stdout);
}

static void die(const char *what)
{
	fprintf(stderr, "wlime: %s\n", what);
	exit(1);
}

/* A buffer of `colour`, with a black w x h box at bx,by if bw > 0. */
static struct wl_buffer *make_buffer(int w, int h, uint32_t colour, int bx, int by, int bw, int bh)
{
	int stride = w * 4, size = stride * h;
	int fd = memfd_create("wlime", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, size) < 0)
		die("memfd");
	uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (px == MAP_FAILED)
		die("mmap");
	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++)
			px[y * w + x] = (x >= bx && x < bx + bw && y >= by && y < by + bh) ? 0xff000000 : colour;
	munmap(px, size);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
	struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_XRGB8888);
	wl_shm_pool_destroy(pool);
	close(fd);
	return buf;
}

static void registry_global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t version)
{
	(void)data;
	(void)version;
	if (!strcmp(iface, wl_compositor_interface.name))
		compositor = wl_registry_bind(reg, name, &wl_compositor_interface, 4);
	else if (!strcmp(iface, wl_shm_interface.name))
		shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
	else if (!strcmp(iface, wl_seat_interface.name) && !seat)
		seat = wl_registry_bind(reg, name, &wl_seat_interface, 5);
	else if (!strcmp(iface, xdg_wm_base_interface.name))
		wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, 1);
	else if (!strcmp(iface, zxdg_decoration_manager_v1_interface.name))
		deco_mgr = wl_registry_bind(reg, name, &zxdg_decoration_manager_v1_interface, 1);
	else if (!strcmp(iface, zwp_text_input_manager_v3_interface.name))
		ti_mgr = wl_registry_bind(reg, name, &zwp_text_input_manager_v3_interface, 1);
	else if (!strcmp(iface, zwp_input_method_manager_v2_interface.name))
		im_mgr = wl_registry_bind(reg, name, &zwp_input_method_manager_v2_interface, 1);
	else if (!strcmp(iface, xdg_system_bell_v1_interface.name))
		bell = wl_registry_bind(reg, name, &xdg_system_bell_v1_interface, 1);
}

static void registry_remove(void *data, struct wl_registry *reg, uint32_t name)
{
	(void)data;
	(void)reg;
	(void)name;
}

static const struct wl_registry_listener registry_listener = {registry_global, registry_remove};

static void wm_ping(void *data, struct xdg_wm_base *base, uint32_t serial)
{
	(void)data;
	xdg_wm_base_pong(base, serial);
}

static const struct xdg_wm_base_listener wm_listener = {wm_ping};

/* ---- app ---- */

#define APP_W 300
#define APP_H 150

static struct wl_surface *app_surface;
static struct zwp_text_input_v3 *text_input;
static int cursor_x = 40, cursor_y = 60;
static char *pend_preedit, *pend_commit;
static uint32_t pend_before, pend_after;
static volatile sig_atomic_t ring_surface, ring_none;
/* Wakes the loop when a signal arrives, so the bell rings at once. */
static int wake[2];

static void xdg_surface_configure(void *data, struct xdg_surface *xdg, uint32_t serial)
{
	(void)data;
	xdg_surface_ack_configure(xdg, serial);
	wl_surface_attach(app_surface, make_buffer(APP_W, APP_H, 0xffffffff, cursor_x, cursor_y, 2, 18), 0, 0);
	wl_surface_damage_buffer(app_surface, 0, 0, APP_W, APP_H);
	wl_surface_commit(app_surface);
}

static const struct xdg_surface_listener xdg_surface_listener = {xdg_surface_configure};

static void top_configure(void *data, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *states)
{
	(void)data;
	(void)t;
	(void)w;
	(void)h;
	(void)states;
}

static void top_close(void *data, struct xdg_toplevel *t)
{
	(void)data;
	(void)t;
	exit(0);
}

static const struct xdg_toplevel_listener top_listener = {.configure = top_configure, .close = top_close};

static void ti_enter(void *data, struct zwp_text_input_v3 *ti, struct wl_surface *surface)
{
	(void)data;
	(void)surface;
	say("enter");
	zwp_text_input_v3_enable(ti);
	zwp_text_input_v3_set_surrounding_text(ti, "hello world", 5, 5);
	zwp_text_input_v3_set_text_change_cause(ti, ZWP_TEXT_INPUT_V3_CHANGE_CAUSE_OTHER);
	zwp_text_input_v3_set_content_type(ti, ZWP_TEXT_INPUT_V3_CONTENT_HINT_SPELLCHECK, ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_NORMAL);
	zwp_text_input_v3_set_cursor_rectangle(ti, cursor_x, cursor_y, 2, 18);
	zwp_text_input_v3_commit(ti);
}

static void ti_leave(void *data, struct zwp_text_input_v3 *ti, struct wl_surface *surface)
{
	(void)data;
	(void)surface;
	say("leave");
	zwp_text_input_v3_disable(ti);
	zwp_text_input_v3_commit(ti);
}

static void ti_preedit(void *data, struct zwp_text_input_v3 *ti, const char *text, int32_t begin, int32_t end)
{
	(void)data;
	(void)ti;
	(void)begin;
	(void)end;
	free(pend_preedit);
	pend_preedit = text ? strdup(text) : NULL;
}

static void ti_commit(void *data, struct zwp_text_input_v3 *ti, const char *text)
{
	(void)data;
	(void)ti;
	free(pend_commit);
	pend_commit = text ? strdup(text) : NULL;
}

static void ti_delete(void *data, struct zwp_text_input_v3 *ti, uint32_t before, uint32_t after)
{
	(void)data;
	(void)ti;
	pend_before = before;
	pend_after = after;
}

static void ti_done(void *data, struct zwp_text_input_v3 *ti, uint32_t serial)
{
	(void)data;
	(void)ti;
	(void)serial;
	say("done preedit=%s commit=%s delete=%u,%u", pend_preedit ? pend_preedit : "", pend_commit ? pend_commit : "",
	    pend_before, pend_after);
	free(pend_preedit);
	free(pend_commit);
	pend_preedit = pend_commit = NULL;
	pend_before = pend_after = 0;
}

static const struct zwp_text_input_v3_listener ti_listener = {
	.enter = ti_enter,
	.leave = ti_leave,
	.preedit_string = ti_preedit,
	.commit_string = ti_commit,
	.delete_surrounding_text = ti_delete,
	.done = ti_done,
};

static void kb_keymap(void *d, struct wl_keyboard *k, uint32_t f, int32_t fd, uint32_t s)
{
	(void)d;
	(void)k;
	(void)f;
	(void)s;
	close(fd);
}
static void kb_enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf, struct wl_array *keys)
{
	(void)d;
	(void)k;
	(void)s;
	(void)sf;
	(void)keys;
}
static void kb_leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf)
{
	(void)d;
	(void)k;
	(void)s;
	(void)sf;
}
static void kb_key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t key, uint32_t state)
{
	(void)d;
	(void)k;
	(void)s;
	(void)t;
	say("key %u %u", key, state);
}
static void kb_mods(void *d, struct wl_keyboard *k, uint32_t s, uint32_t a, uint32_t b, uint32_t c, uint32_t g)
{
	(void)d;
	(void)k;
	(void)s;
	(void)a;
	(void)b;
	(void)c;
	(void)g;
}
static void kb_repeat(void *d, struct wl_keyboard *k, int32_t r, int32_t delay)
{
	(void)d;
	(void)k;
	(void)r;
	(void)delay;
}

static const struct wl_keyboard_listener kb_listener = {kb_keymap, kb_enter, kb_leave, kb_key, kb_mods, kb_repeat};

static void on_signal(int sig)
{
	if (sig == SIGUSR1)
		ring_surface = 1;
	else
		ring_none = 1;
	if (write(wake[1], "x", 1) < 0) {
	}
}

/* Dispatches until the display closes, ringing the bell on a signal. */
static void run_loop(void)
{
	struct pollfd pfd[2] = {{wl_display_get_fd(display), POLLIN, 0}, {wake[0], POLLIN, 0}};
	char drain[16];
	for (;;) {
		if (ring_surface || ring_none) {
			if (!bell)
				die("no xdg_system_bell_v1");
			xdg_system_bell_v1_ring(bell, ring_surface ? app_surface : NULL);
			say("rang %s", ring_surface ? "surface" : "none");
			ring_surface = ring_none = 0;
		}
		while (wl_display_prepare_read(display) != 0)
			if (wl_display_dispatch_pending(display) < 0)
				exit(0);
		wl_display_flush(display);
		if (poll(pfd, 2, -1) > 0 && (pfd[0].revents & POLLIN)) {
			if (wl_display_read_events(display) < 0)
				exit(0);
		} else
			wl_display_cancel_read(display);
		if (pfd[1].revents & POLLIN && read(wake[0], drain, sizeof drain) < 0) {
		}
		if (wl_display_dispatch_pending(display) < 0)
			exit(0);
	}
}

static int run_app(const char *title)
{
	if (!compositor || !wm_base || !seat)
		die("missing globals");
	if (!ti_mgr)
		die("no zwp_text_input_manager_v3");
	if (pipe2(wake, O_CLOEXEC | O_NONBLOCK) < 0)
		die("pipe");
	struct sigaction sa = {0};
	sa.sa_handler = on_signal;
	sigaction(SIGUSR1, &sa, NULL);
	sigaction(SIGUSR2, &sa, NULL);
	wl_keyboard_add_listener(wl_seat_get_keyboard(seat), &kb_listener, NULL);
	text_input = zwp_text_input_manager_v3_get_text_input(ti_mgr, seat);
	zwp_text_input_v3_add_listener(text_input, &ti_listener, NULL);
	app_surface = wl_compositor_create_surface(compositor);
	struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(wm_base, app_surface);
	xdg_surface_add_listener(xs, &xdg_surface_listener, NULL);
	struct xdg_toplevel *top = xdg_surface_get_toplevel(xs);
	xdg_toplevel_add_listener(top, &top_listener, NULL);
	xdg_toplevel_set_title(top, title);
	xdg_toplevel_set_app_id(top, "wlime");
	if (deco_mgr)
		zxdg_toplevel_decoration_v1_set_mode(zxdg_decoration_manager_v1_get_toplevel_decoration(deco_mgr, top),
						     ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
	wl_surface_commit(app_surface);
	say("ready");
	run_loop();
	return 0;
}

/* ---- input method ---- */

static struct zwp_input_method_v2 *im;
static struct zwp_input_method_keyboard_grab_v2 *grab;
static struct wl_surface *popup_surface;
static int popup_w = 160, popup_h = 60;
static int pending_active, active;
static uint32_t im_serial;
static char preedit[256];

static void im_activate(void *d, struct zwp_input_method_v2 *m)
{
	(void)d;
	(void)m;
	pending_active = 1;
}

static void im_deactivate(void *d, struct zwp_input_method_v2 *m)
{
	(void)d;
	(void)m;
	pending_active = 0;
}

static void im_surrounding(void *d, struct zwp_input_method_v2 *m, const char *text, uint32_t cursor, uint32_t anchor)
{
	(void)d;
	(void)m;
	say("surrounding %s %u %u", text, cursor, anchor);
}

static void im_cause(void *d, struct zwp_input_method_v2 *m, uint32_t cause)
{
	(void)d;
	(void)m;
	(void)cause;
}

static void im_content(void *d, struct zwp_input_method_v2 *m, uint32_t hint, uint32_t purpose)
{
	(void)d;
	(void)m;
	say("content %u %u", hint, purpose);
}

static void draw_popup(void)
{
	wl_surface_attach(popup_surface, make_buffer(popup_w, popup_h, 0xff3060d0, 8, 8, popup_w - 16, 4), 0, 0);
	wl_surface_damage_buffer(popup_surface, 0, 0, popup_w, popup_h);
	wl_surface_commit(popup_surface);
}

static void popup_rect(void *d, struct zwp_input_popup_surface_v2 *p, int32_t x, int32_t y, int32_t w, int32_t h)
{
	(void)d;
	(void)p;
	say("rect %d %d %d %d", x, y, w, h);
	draw_popup();
}

static const struct zwp_input_popup_surface_v2_listener popup_listener = {popup_rect};

static void grab_keymap(void *d, struct zwp_input_method_keyboard_grab_v2 *g, uint32_t f, int32_t fd, uint32_t s)
{
	(void)d;
	(void)g;
	(void)f;
	(void)s;
	close(fd);
}

static void im_send_preedit(void)
{
	int n = (int)strlen(preedit);
	zwp_input_method_v2_set_preedit_string(im, preedit, n, n);
}

static void grab_key(void *d, struct zwp_input_method_keyboard_grab_v2 *g, uint32_t s, uint32_t t, uint32_t key, uint32_t state)
{
	(void)d;
	(void)g;
	(void)s;
	(void)t;
	/* evdev codes of a QWERTY keyboard */
	static const char rows[] = "qwertyuiop\0\0\0\0asdfghjkl\0\0\0\0\0zxcvbnm";
	if (state != WL_KEYBOARD_KEY_STATE_PRESSED)
		return;
	say("key %u", key);
	size_t n = strlen(preedit);
	if (key >= 16 && key <= 50 && rows[key - 16]) {
		if (n + 1 < sizeof preedit) {
			preedit[n] = rows[key - 16];
			preedit[n + 1] = 0;
		}
		im_send_preedit();
	} else if (key == 28) { /* KEY_ENTER */
		char out[300];
		snprintf(out, sizeof out, "IME:%s", preedit);
		preedit[0] = 0;
		zwp_input_method_v2_commit_string(im, out);
	} else if (key == 14 && n == 0) { /* KEY_BACKSPACE */
		zwp_input_method_v2_delete_surrounding_text(im, 1, 0);
	} else
		return;
	zwp_input_method_v2_commit(im, im_serial);
}

static void grab_mods(void *d, struct zwp_input_method_keyboard_grab_v2 *g, uint32_t s, uint32_t a, uint32_t b, uint32_t c, uint32_t gr)
{
	(void)d;
	(void)g;
	(void)s;
	(void)a;
	(void)b;
	(void)c;
	(void)gr;
}

static void grab_repeat(void *d, struct zwp_input_method_keyboard_grab_v2 *g, int32_t r, int32_t delay)
{
	(void)d;
	(void)g;
	(void)r;
	(void)delay;
}

static const struct zwp_input_method_keyboard_grab_v2_listener grab_listener = {grab_keymap, grab_key, grab_mods, grab_repeat};

static void im_done(void *d, struct zwp_input_method_v2 *m)
{
	(void)d;
	im_serial++;
	if (pending_active == active)
		return;
	active = pending_active;
	say(active ? "activate" : "deactivate");
	if (!active)
		return;
	preedit[0] = 0;
	if (!grab) {
		grab = zwp_input_method_v2_grab_keyboard(m);
		zwp_input_method_keyboard_grab_v2_add_listener(grab, &grab_listener, NULL);
	}
	if (!popup_surface) {
		popup_surface = wl_compositor_create_surface(compositor);
		struct zwp_input_popup_surface_v2 *p = zwp_input_method_v2_get_input_popup_surface(m, popup_surface);
		zwp_input_popup_surface_v2_add_listener(p, &popup_listener, NULL);
		draw_popup();
	}
}

static void im_unavailable(void *d, struct zwp_input_method_v2 *m)
{
	(void)d;
	(void)m;
	say("unavailable");
	exit(3);
}

static const struct zwp_input_method_v2_listener im_listener = {im_activate, im_deactivate, im_surrounding, im_cause,
								  im_content, im_done, im_unavailable};

static int run_im(void)
{
	if (pipe2(wake, O_CLOEXEC | O_NONBLOCK) < 0)
		die("pipe");
	if (!im_mgr)
		die("no zwp_input_method_manager_v2");
	im = zwp_input_method_manager_v2_get_input_method(im_mgr, seat);
	zwp_input_method_v2_add_listener(im, &im_listener, NULL);
	wl_display_roundtrip(display);
	say("ready");
	run_loop();
	return 0;
}

int main(int argc, char **argv)
{
	if (argc < 2)
		goto usage;
	display = wl_display_connect(NULL);
	if (!display)
		die("cannot connect");
	struct wl_registry *reg = wl_display_get_registry(display);
	wl_registry_add_listener(reg, &registry_listener, NULL);
	wl_display_roundtrip(display);
	if (wm_base)
		xdg_wm_base_add_listener(wm_base, &wm_listener, NULL);
	if (!strcmp(argv[1], "app") && (argc == 3 || argc == 5)) {
		if (argc == 5) {
			cursor_x = atoi(argv[3]);
			cursor_y = atoi(argv[4]);
		}
		return run_app(argv[2]);
	}
	if (!strcmp(argv[1], "im") && argc <= 3) {
		if (argc == 3 && sscanf(argv[2], "%dx%d", &popup_w, &popup_h) != 2)
			goto usage;
		return run_im();
	}
	if (!strcmp(argv[1], "bell") && argc == 2) {
		if (!bell)
			die("no xdg_system_bell_v1");
		xdg_system_bell_v1_ring(bell, NULL);
		wl_display_roundtrip(display);
		return 0;
	}
usage:
	fprintf(stderr, "usage: wlime app TITLE [CX CY] | wlime im [WxH] | wlime bell\n");
	return 2;
}
