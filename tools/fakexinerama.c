/*
 * fakexinerama.so: preloaded into the reference wmaker so it sees several
 * Xinerama heads on one rootful Xwayland screen. FAKE_XINERAMA lists them
 * as X,Y,W,H separated by semicolons, such as
 * "0,0,1024,768;1024,0,800,600".
 * Rootful Xwayland has one screen and no Xinerama, so this is how the
 * reference runs Window Maker's multi-head code paths.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <X11/Xlib.h>
#include <X11/extensions/Xinerama.h>

static int parse(XineramaScreenInfo *out, int max)
{
	const char *s = getenv("FAKE_XINERAMA");
	int n = 0;
	int x, y, w, h, used;

	if (!s)
		return 0;
	while (n < max && sscanf(s, " %d,%d,%d,%d%n", &x, &y, &w, &h, &used) == 4) {
		out[n].screen_number = n;
		out[n].x_org = (short)x;
		out[n].y_org = (short)y;
		out[n].width = (short)w;
		out[n].height = (short)h;
		n++;
		s += used;
		if (*s == ';')
			s++;
	}
	return n;
}

Bool XineramaIsActive(Display *dpy)
{
	XineramaScreenInfo info[16];

	(void)dpy;
	return parse(info, 16) > 0;
}

Bool XineramaQueryExtension(Display *dpy, int *event_base, int *error_base)
{
	(void)dpy;
	*event_base = 0;
	*error_base = 0;
	return True;
}

XineramaScreenInfo *XineramaQueryScreens(Display *dpy, int *number)
{
	XineramaScreenInfo info[16];
	XineramaScreenInfo *ret;
	int n = parse(info, 16);

	(void)dpy;
	*number = n;
	if (n == 0)
		return NULL;
	/* The caller frees it with XFree, which is free. */
	ret = malloc(sizeof(info[0]) * n);
	if (ret)
		memcpy(ret, info, sizeof(info[0]) * n);
	return ret;
}
