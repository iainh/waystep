/*
 * xinput: scripted pointer and keyboard input through XTest, for driving the
 * reference Window Maker.
 *
 * Usage: xinput CMD... where each command is one of
 *   motion X Y           move the pointer to X,Y on the root window
 *   click B | down B | up B
 *                        press and release, press, or release button B
 *   key K | keydown K | keyup K
 *                        the same for the key with keysym name K
 *   sleep MS             flush and wait MS milliseconds
 * Commands run in order on $DISPLAY. Exit status 2 on a bad command.
 */
#include <X11/Xlib.h>
#include <X11/extensions/XTest.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static void pause_ms(Display *dpy, long ms)
{
	XSync(dpy, False);
	struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
	nanosleep(&ts, NULL);
}

static long number(const char *s)
{
	char *end;
	long v = strtol(s, &end, 10);
	if (*s == 0 || *end) {
		fprintf(stderr, "xinput: bad number %s\n", s);
		exit(2);
	}
	return v;
}

static KeyCode keycode(Display *dpy, const char *name)
{
	KeySym sym = XStringToKeysym(name);
	KeyCode code = sym == NoSymbol ? 0 : XKeysymToKeycode(dpy, sym);
	if (!code) {
		fprintf(stderr, "xinput: unknown key %s\n", name);
		exit(2);
	}
	return code;
}

int main(int argc, char **argv)
{
	Display *dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "xinput: cannot open display\n");
		return 2;
	}
	int ev, er, maj, min;
	if (!XTestQueryExtension(dpy, &ev, &er, &maj, &min)) {
		fprintf(stderr, "xinput: no XTest extension\n");
		return 2;
	}

	for (int i = 1; i < argc; i++) {
		const char *cmd = argv[i];
		int args = !strcmp(cmd, "motion") ? 2 : 1;
		if (i + args >= argc) {
			fprintf(stderr, "xinput: %s needs %d argument(s)\n", cmd, args);
			return 2;
		}
		if (!strcmp(cmd, "motion")) {
			XTestFakeMotionEvent(dpy, -1, number(argv[i + 1]), number(argv[i + 2]), CurrentTime);
		} else if (!strcmp(cmd, "click") || !strcmp(cmd, "down") || !strcmp(cmd, "up")) {
			unsigned b = number(argv[i + 1]);
			if (strcmp(cmd, "up"))
				XTestFakeButtonEvent(dpy, b, True, CurrentTime);
			if (strcmp(cmd, "down"))
				XTestFakeButtonEvent(dpy, b, False, CurrentTime);
		} else if (!strcmp(cmd, "key") || !strcmp(cmd, "keydown") || !strcmp(cmd, "keyup")) {
			KeyCode k = keycode(dpy, argv[i + 1]);
			if (strcmp(cmd, "keyup"))
				XTestFakeKeyEvent(dpy, k, True, CurrentTime);
			if (strcmp(cmd, "keydown"))
				XTestFakeKeyEvent(dpy, k, False, CurrentTime);
		} else if (!strcmp(cmd, "sleep")) {
			pause_ms(dpy, number(argv[i + 1]));
		} else {
			fprintf(stderr, "xinput: unknown command %s\n", cmd);
			return 2;
		}
		i += args;
		XFlush(dpy);
	}
	XSync(dpy, False);
	XCloseDisplay(dpy);
	return 0;
}
