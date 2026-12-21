/*
 * xdockapp: a minimal X dockapp, for the dockapp parity tests.
 *
 * Usage: xdockapp [-g WxH] [-c RRGGBB] [-k RRGGBB] [-a NAME] [-n] [-m] [-d]
 *                 [-w] [-x MS]
 *
 * Maps a main window in WithdrawnState, its own window group, whose
 * WM_HINTS icon window (WxH, default 48x48) is filled with the colour
 * -c (default ff0000). Each button press on either window swaps the
 * colour with -k (default 00ff00). WM_CLASS is (NAME, "DockApp"), NAME
 * defaulting to "xdockapp", and WM_COMMAND is the command line. -n leaves
 * out the icon window, so the window manager shows an ordinary tile.
 * -m maps the icon window itself, half a second before the main window,
 * as some dockapps do. -d makes the icon window XdndAware, so the window
 * manager leaves drops on the tile to the dockapp.
 * -w also maps an ordinary 120x80 window, of class "DockAppPrefs", in
 * the dockapp's window group, as a dockapp's preferences window is. -x MS destroys the main window
 * MS milliseconds after mapping it, and keeps running.
 * Exits when its main window is destroyed (unless -x) or the connection
 * breaks.
 */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void usage(void)
{
	fprintf(stderr, "usage: xdockapp [-g WxH] [-c RRGGBB] [-k RRGGBB] [-a NAME] [-n] [-m] [-d] [-w] [-x MS]\n");
	exit(2);
}

static unsigned long parse_rgb(const char *s)
{
	char *end;
	unsigned long rgb = strtoul(s, &end, 16);
	if (*end || strlen(s) != 6)
		usage();
	return rgb;
}

static unsigned long pixel(Display *dpy, int scr, unsigned long rgb)
{
	XColor col = {
		.red = ((rgb >> 16) & 0xff) * 257,
		.green = ((rgb >> 8) & 0xff) * 257,
		.blue = (rgb & 0xff) * 257,
		.flags = DoRed | DoGreen | DoBlue,
	};
	XAllocColor(dpy, DefaultColormap(dpy, scr), &col);
	return col.pixel;
}

int main(int argc, char **argv)
{
	unsigned w = 48, h = 48;
	unsigned long rgb[2] = { 0xff0000, 0x00ff00 };
	const char *name = "xdockapp";
	int no_icon = 0, map_icon = 0, dnd_aware = 0, group_win = 0, destroy_ms = 0;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-n")) {
			no_icon = 1;
			continue;
		}
		if (!strcmp(argv[i], "-m")) {
			map_icon = 1;
			continue;
		}
		if (!strcmp(argv[i], "-d")) {
			dnd_aware = 1;
			continue;
		}
		if (!strcmp(argv[i], "-w")) {
			group_win = 1;
			continue;
		}
		if (i + 1 >= argc)
			usage();
		if (!strcmp(argv[i], "-g")) {
			int gx, gy;
			int mask = XParseGeometry(argv[++i], &gx, &gy, &w, &h);
			if (!(mask & WidthValue) || !(mask & HeightValue))
				usage();
		} else if (!strcmp(argv[i], "-c"))
			rgb[0] = parse_rgb(argv[++i]);
		else if (!strcmp(argv[i], "-k"))
			rgb[1] = parse_rgb(argv[++i]);
		else if (!strcmp(argv[i], "-a"))
			name = argv[++i];
		else if (!strcmp(argv[i], "-x")) {
			destroy_ms = atoi(argv[++i]);
			if (destroy_ms < 1)
				usage();
		} else
			usage();
	}

	Display *dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "xdockapp: cannot open display\n");
		return 1;
	}
	int scr = DefaultScreen(dpy);
	unsigned long px[2] = { pixel(dpy, scr, rgb[0]), pixel(dpy, scr, rgb[1]) };
	int which = 0;
	Window root = RootWindow(dpy, scr);
	XSetWindowAttributes swa = { .background_pixel = px[0], .event_mask = ButtonPressMask | StructureNotifyMask };
	Window main_win = XCreateWindow(dpy, root, 0, 0, w, h, 0, CopyFromParent, InputOutput, CopyFromParent,
					CWBackPixel | CWEventMask, &swa);
	Window icon_win = None;
	if (!no_icon)
		icon_win = XCreateWindow(dpy, root, 0, 0, w, h, 0, CopyFromParent, InputOutput, CopyFromParent,
					 CWBackPixel | CWEventMask, &swa);

	XStoreName(dpy, main_win, name);
	XClassHint class = { .res_name = (char *)name, .res_class = "DockApp" };
	XSetClassHint(dpy, main_win, &class);
	XWMHints hints = {
		.flags = StateHint | WindowGroupHint | (icon_win ? IconWindowHint : 0),
		.initial_state = WithdrawnState,
		.window_group = main_win,
		.icon_window = icon_win,
	};
	XSetWMHints(dpy, main_win, &hints);
	if (dnd_aware && icon_win) {
		long version = 5;
		XChangeProperty(dpy, icon_win, XInternAtom(dpy, "XdndAware", False), XA_ATOM, 32, PropModeReplace,
				(unsigned char *)&version, 1);
	}
	XSetCommand(dpy, main_win, argv, argc);
	if (map_icon && icon_win) {
		XMapWindow(dpy, icon_win);
		XSync(dpy, False);
		usleep(500000);
	}
	XMapWindow(dpy, main_win);
	XFlush(dpy);
	if (group_win) {
		Window other = XCreateWindow(dpy, root, 0, 0, 120, 80, 0, CopyFromParent, InputOutput, CopyFromParent,
					     CWBackPixel | CWEventMask, &swa);
		XStoreName(dpy, other, name);
		/* Not "DockApp", which marks a window as a dockapp's. */
		XClassHint oclass = { .res_name = (char *)name, .res_class = "DockAppPrefs" };
		XSetClassHint(dpy, other, &oclass);
		XWMHints oh = { .flags = StateHint | WindowGroupHint, .initial_state = NormalState, .window_group = main_win };
		XSetWMHints(dpy, other, &oh);
		XMapWindow(dpy, other);
		XFlush(dpy);
	}
	if (destroy_ms) {
		XSync(dpy, False);
		usleep(destroy_ms * 1000);
		XDestroyWindow(dpy, main_win);
		XFlush(dpy);
	}

	for (;;) {
		XEvent ev;
		XNextEvent(dpy, &ev);
		if (ev.type == ButtonPress) {
			which = !which;
			XSetWindowBackground(dpy, main_win, px[which]);
			XClearWindow(dpy, main_win);
			if (icon_win) {
				XSetWindowBackground(dpy, icon_win, px[which]);
				XClearWindow(dpy, icon_win);
			}
			XFlush(dpy);
		} else if (ev.type == DestroyNotify && ev.xdestroywindow.window == main_win && !destroy_ms) {
			break;
		}
	}
	XCloseDisplay(dpy);
	return 0;
}
