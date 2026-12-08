/*
 * xsolid: an X client that maps solid-colour windows, for parity tests.
 *
 * Usage: xsolid [-g WxH[+X+Y]] [-t TITLE] [-c RRGGBB] [-n COUNT]
 *               [-i normal|iconic] [-a NAME]
 *
 * Sets WM_NAME and _NET_WM_NAME to TITLE (default "xsolid"),
 * WM_CLASS = ("xsolid", "XSolid"), and WM_PROTOCOLS with WM_DELETE_WINDOW
 * (without it Window Maker shows the kill button instead of the close
 * button). USPosition/USSize are set only when +X+Y is given. -i sets the
 * WM_HINTS initial state. -a NAME sets WM_CLASS = (NAME, NAME) and a
 * WM_HINTS window group led by the first window, the way waystep treats a
 * Wayland app_id. Runs until every window is closed.
 */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void usage(void)
{
	fprintf(stderr, "usage: xsolid [-g WxH[+X+Y]] [-t TITLE] [-c RRGGBB] [-n COUNT] [-i normal|iconic] [-a NAME]\n");
	exit(2);
}

int main(int argc, char **argv)
{
	unsigned w = 300, h = 200;
	int x = 0, y = 0, positioned = 0, iconic = 0, count = 1;
	const char *title = "xsolid", *app = NULL;
	unsigned long rgb = 0xffffff;

	for (int i = 1; i < argc; i++) {
		if (i + 1 >= argc)
			usage();
		if (!strcmp(argv[i], "-g")) {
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

	Atom wm_delete = XInternAtom(dpy, "WM_DELETE_WINDOW", False);
	Atom net_wm_name = XInternAtom(dpy, "_NET_WM_NAME", False);
	Atom utf8 = XInternAtom(dpy, "UTF8_STRING", False);
	Window leader = None;

	for (int n = 0; n < count; n++) {
		XSetWindowAttributes attrs = { .background_pixel = col.pixel, .event_mask = StructureNotifyMask };
		Window win = XCreateWindow(dpy, RootWindow(dpy, scr), x, y, w, h, 0, CopyFromParent, InputOutput,
					   CopyFromParent, CWBackPixel | CWEventMask, &attrs);
		if (leader == None)
			leader = win;

		XSizeHints *size = XAllocSizeHints();
		size->flags = positioned ? (USPosition | USSize) : PSize;
		size->x = x;
		size->y = y;
		size->width = w;
		size->height = h;
		XSetWMNormalHints(dpy, win, size);
		XFree(size);

		XWMHints *hints = XAllocWMHints();
		hints->flags = StateHint | InputHint;
		hints->input = True;
		hints->initial_state = iconic ? IconicState : NormalState;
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
		XStoreName(dpy, win, title);
		XChangeProperty(dpy, win, net_wm_name, utf8, 8, PropModeReplace, (const unsigned char *)title,
				strlen(title));
		XSetWMProtocols(dpy, win, &wm_delete, 1);
		XMapWindow(dpy, win);
	}
	XFlush(dpy);

	for (;;) {
		XEvent ev;
		XNextEvent(dpy, &ev);
		if (ev.type == ClientMessage && (Atom)ev.xclient.data.l[0] == wm_delete) {
			XDestroyWindow(dpy, ev.xclient.window);
			XFlush(dpy);
			if (--count == 0)
				return 0;
		}
	}
}
