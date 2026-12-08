/*
 * nograb.so: preloaded into the reference wmaker so XGrabServer does
 * nothing. Window Maker grabs the server while it draws move and resize
 * outlines; a grabbed server would block the captures that compare them.
 */
#include <X11/Xlib.h>

int XGrabServer(Display *dpy)
{
	(void)dpy;
	return 1;
}

int XUngrabServer(Display *dpy)
{
	(void)dpy;
	return 1;
}
