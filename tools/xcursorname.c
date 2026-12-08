/*
 * xcursorname: prints the name of the cursor the pointer shows on $DISPLAY
 * (XFixesGetCursorImage), or "-" for a cursor without a name. Cursors
 * libXcursor loads from a theme carry the theme's name for them.
 */
#include <X11/Xlib.h>
#include <X11/extensions/Xfixes.h>
#include <stdio.h>

int main(void)
{
	Display *dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "xcursorname: cannot open display\n");
		return 2;
	}
	int ev, er;
	if (!XFixesQueryExtension(dpy, &ev, &er)) {
		fprintf(stderr, "xcursorname: no XFixes extension\n");
		return 2;
	}
	XFixesCursorImage *img = XFixesGetCursorImage(dpy);
	if (!img) {
		fprintf(stderr, "xcursorname: no cursor image\n");
		return 2;
	}
	printf("%s\n", img->name && img->name[0] ? img->name : "-");
	XFree(img);
	XCloseDisplay(dpy);
	return 0;
}
