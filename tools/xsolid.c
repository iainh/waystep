/*
 * xsolid: an X client that maps solid-colour windows, for parity tests.
 *
 * Usage: xsolid [-g WxH[+X+Y]] [-t TITLE] [-c RRGGBB] [-n COUNT]
 *               [-i normal|iconic] [-a NAME] [-P] [-D] [-f] [-T WxH]
 *               [-M HEX] [-y TYPE] [-U MS]
 *
 * Sets WM_NAME and _NET_WM_NAME to TITLE (default "xsolid"),
 * WM_CLASS = ("xsolid", "XSolid"), and WM_PROTOCOLS with WM_DELETE_WINDOW
 * (without it Window Maker shows the kill button instead of the close
 * button). USPosition/USSize are set only when +X+Y is given. -i sets the
 * WM_HINTS initial state. -a NAME sets WM_CLASS = (NAME, NAME) and a
 * WM_HINTS window group led by the first window, the way waystep treats a
 * Wayland app_id. Runs until every window is closed.
 *
 * For the X11 parity tests:
 *   -P       PPosition|PSize instead of USPosition|USSize
 *   -D       no WM_DELETE_WINDOW in WM_PROTOCOLS
 *   -f       a fixed size: PMinSize = PMaxSize = WxH
 *   -T WxH   also map a window "Transient", WM_TRANSIENT_FOR the first one
 *   -M HEX   _MOTIF_WM_HINTS with MWM_HINTS_DECORATIONS and decorations HEX
 *   -y TYPE  _NET_WM_WINDOW_TYPE_TYPE, e.g. DIALOG, TOOLBAR or SPLASH
 *   -k       each button press a window gets inverts its colour, to show
 *            which clicks reach the client
 *   -U MS    set the WM_HINTS UrgencyHint MS milliseconds after mapping
 * -P, -D, -f, -M, -y and -i apply to the main windows, not the transient.
 */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void usage(void)
{
	fprintf(stderr, "usage: xsolid [-g WxH[+X+Y]] [-t TITLE] [-c RRGGBB] [-n COUNT] [-i normal|iconic] [-a NAME]\n"
			"              [-P] [-D] [-f] [-T WxH] [-M HEX] [-y TYPE] [-k] [-U MS]\n");
	exit(2);
}

int main(int argc, char **argv)
{
	unsigned w = 300, h = 200;
	int x = 0, y = 0, positioned = 0, iconic = 0, count = 1;
	int program_pos = 0, no_delete = 0, fixed = 0, motif = -1, clicks = 0;
	unsigned tw = 0, th = 0;
	const char *title = "xsolid", *app = NULL, *type = NULL;
	unsigned long rgb = 0xffffff;
	int urgent_ms = -1;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-P")) {
			program_pos = 1;
			continue;
		} else if (!strcmp(argv[i], "-D")) {
			no_delete = 1;
			continue;
		} else if (!strcmp(argv[i], "-f")) {
			fixed = 1;
			continue;
		} else if (!strcmp(argv[i], "-k")) {
			clicks = 1;
			continue;
		}
		if (i + 1 >= argc)
			usage();
		if (!strcmp(argv[i], "-T")) {
			int gx, gy;
			int mask = XParseGeometry(argv[++i], &gx, &gy, &tw, &th);
			if (!(mask & WidthValue) || !(mask & HeightValue))
				usage();
		} else if (!strcmp(argv[i], "-M")) {
			char *end;
			motif = (int)strtol(argv[++i], &end, 16);
			if (*end)
				usage();
		} else if (!strcmp(argv[i], "-y"))
			type = argv[++i];
		else if (!strcmp(argv[i], "-g")) {
			int gx, gy;
			unsigned gw, gh;
			int mask = XParseGeometry(argv[++i], &gx, &gy, &gw, &gh);
			if (!(mask & WidthValue) || !(mask & HeightValue))
				usage();
			w = gw;
			h = gh;
			if ((mask & XValue) && (mask & YValue)) {
				x = gx;
				y = gy;
				positioned = 1;
			}
		} else if (!strcmp(argv[i], "-t"))
			title = argv[++i];
		else if (!strcmp(argv[i], "-c")) {
			char *end;
			rgb = strtoul(argv[++i], &end, 16);
			if (*end || strlen(argv[i]) != 6)
				usage();
		} else if (!strcmp(argv[i], "-n")) {
			count = atoi(argv[++i]);
			if (count < 1)
				usage();
		} else if (!strcmp(argv[i], "-i")) {
			i++;
			if (!strcmp(argv[i], "iconic"))
				iconic = 1;
			else if (strcmp(argv[i], "normal"))
				usage();
		} else if (!strcmp(argv[i], "-a"))
			app = argv[++i];
		else if (!strcmp(argv[i], "-U"))
			urgent_ms = atoi(argv[++i]);
		else
			usage();
	}

	Display *dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "xsolid: cannot open display\n");
		return 1;
	}
	int scr = DefaultScreen(dpy);
	Colormap cmap = DefaultColormap(dpy, scr);
	XColor col = {
		.red = ((rgb >> 16) & 0xff) * 257,
		.green = ((rgb >> 8) & 0xff) * 257,
		.blue = (rgb & 0xff) * 257,
		.flags = DoRed | DoGreen | DoBlue,
	};
	XAllocColor(dpy, cmap, &col);
	XColor inv = {
		.red = (0xff - ((rgb >> 16) & 0xff)) * 257,
		.green = (0xff - ((rgb >> 8) & 0xff)) * 257,
		.blue = (0xff - (rgb & 0xff)) * 257,
		.flags = DoRed | DoGreen | DoBlue,
	};
	XAllocColor(dpy, cmap, &inv);

	Atom wm_delete = XInternAtom(dpy, "WM_DELETE_WINDOW", False);
	Atom net_wm_name = XInternAtom(dpy, "_NET_WM_NAME", False);
	Atom utf8 = XInternAtom(dpy, "UTF8_STRING", False);
	Window leader = None;
	if (tw)
		count++;
	Window *wins = calloc(count, sizeof *wins);
	char *inverted = calloc(count, 1);

	for (int n = 0; n < count; n++) {
		/* The last window is the transient, when there is one. */
		int tr = tw && n == count - 1;
		unsigned ww = tr ? tw : w, wh = tr ? th : h;
		XSetWindowAttributes attrs = {
			.background_pixel = col.pixel,
			.event_mask = StructureNotifyMask | (clicks ? ButtonPressMask : 0),
		};
		Window win = XCreateWindow(dpy, RootWindow(dpy, scr), tr ? 0 : x, tr ? 0 : y, ww, wh, 0, CopyFromParent,
					   InputOutput, CopyFromParent, CWBackPixel | CWEventMask, &attrs);
		if (leader == None)
			leader = win;
		wins[n] = win;

		XSizeHints *size = XAllocSizeHints();
		if (tr)
			size->flags = PSize;
		else if (positioned)
			size->flags = program_pos ? (PPosition | PSize) : (USPosition | USSize);
		else
			size->flags = PSize;
		size->x = x;
		size->y = y;
		size->width = ww;
		size->height = wh;
		if (fixed && !tr) {
			size->flags |= PMinSize | PMaxSize;
			size->min_width = size->max_width = ww;
			size->min_height = size->max_height = wh;
		}
		XSetWMNormalHints(dpy, win, size);
		XFree(size);

		if (tr)
			XSetTransientForHint(dpy, win, leader);
		if (motif >= 0 && !tr) {
			Atom mwm = XInternAtom(dpy, "_MOTIF_WM_HINTS", False);
			long data[5] = { 1 << 1, 0, motif, 0, 0 };
			XChangeProperty(dpy, win, mwm, mwm, 32, PropModeReplace, (unsigned char *)data, 5);
		}
		if (type && !tr) {
			char name[128];
			snprintf(name, sizeof name, "_NET_WM_WINDOW_TYPE_%s", type);
			Atom t = XInternAtom(dpy, name, False);
			XChangeProperty(dpy, win, XInternAtom(dpy, "_NET_WM_WINDOW_TYPE", False), XA_ATOM, 32,
					PropModeReplace, (unsigned char *)&t, 1);
		}

		XWMHints *hints = XAllocWMHints();
		hints->flags = StateHint | InputHint;
		hints->input = True;
		hints->initial_state = iconic && !tr ? IconicState : NormalState;
		if (app) {
			hints->flags |= WindowGroupHint;
			hints->window_group = leader;
		}
		XSetWMHints(dpy, win, hints);
		XFree(hints);

		XClassHint class = {
			.res_name = (char *)(app ? app : "xsolid"),
			.res_class = (char *)(app ? app : "XSolid"),
		};
		XSetClassHint(dpy, win, &class);
		const char *name = tr ? "Transient" : title;
		XStoreName(dpy, win, name);
		XChangeProperty(dpy, win, net_wm_name, utf8, 8, PropModeReplace, (const unsigned char *)name,
				strlen(name));
		XSetWMProtocols(dpy, win, &wm_delete, no_delete && !tr ? 0 : 1);
		XMapWindow(dpy, win);
		/* Map the owner first so that the transient finds it managed. */
		if (tw && n == count - 2)
			XSync(dpy, False);
	}
	XFlush(dpy);

	for (;;) {
		XEvent ev;
		if (urgent_ms >= 0 && !XPending(dpy)) {
			struct pollfd pfd = { .fd = ConnectionNumber(dpy), .events = POLLIN };
			if (poll(&pfd, 1, urgent_ms) == 0) {
				XWMHints *hints = XGetWMHints(dpy, leader);
				if (hints) {
					hints->flags |= XUrgencyHint;
					XSetWMHints(dpy, leader, hints);
					XFree(hints);
				}
				XFlush(dpy);
				urgent_ms = -1;
			}
			continue;
		}
		XNextEvent(dpy, &ev);
		if (ev.type == ButtonPress) {
			for (int n = 0; n < count; n++) {
				if (wins[n] != ev.xbutton.window)
					continue;
				inverted[n] = !inverted[n];
				XSetWindowBackground(dpy, wins[n], inverted[n] ? inv.pixel : col.pixel);
				XClearWindow(dpy, wins[n]);
				XFlush(dpy);
			}
		}
		if (ev.type == ClientMessage && (Atom)ev.xclient.data.l[0] == wm_delete) {
			XDestroyWindow(dpy, ev.xclient.window);
			XFlush(dpy);
			if (--count == 0)
				return 0;
		}
	}
}
