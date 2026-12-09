/*
 * xtree: prints where the window manager put each dockapp's icon window
 * in the X window tree, for the dockapp parity tests.
 *
 * Usage: xtree
 *
 * For each top-level window of class "DockApp" with a WM_HINTS icon
 * window, in stacking order, prints one line: the icon window's map
 * state, geometry in its parent and border width, and the parent's map
 * state, geometry, override-redirect flag and whether the parent is the
 * root. Clients cannot see the save set, so it is not shown.
 */
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <string.h>

static const char *state(int s)
{
	return s == IsViewable ? "viewable" : s == IsUnviewable ? "unviewable" : "unmapped";
}

int main(void)
{
	Display *dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "xtree: cannot open display\n");
		return 1;
	}
	Window root = DefaultRootWindow(dpy), r, p, *kids;
	unsigned n;
	if (!XQueryTree(dpy, root, &r, &p, &kids, &n))
		return 1;
	for (unsigned i = 0; i < n; i++) {
		XClassHint ch;
		if (!XGetClassHint(dpy, kids[i], &ch))
			continue;
		int dockapp = ch.res_class && !strcmp(ch.res_class, "DockApp");
		XFree(ch.res_name);
		XFree(ch.res_class);
		if (!dockapp)
			continue;
		XWMHints *h = XGetWMHints(dpy, kids[i]);
		if (!h || !(h->flags & IconWindowHint)) {
			if (h)
				XFree(h);
			continue;
		}
		Window icon = h->icon_window, parent, *ik;
		unsigned in;
		XFree(h);
		if (!XQueryTree(dpy, icon, &r, &parent, &ik, &in))
			continue;
		if (ik)
			XFree(ik);
		XWindowAttributes ia, pa;
		XGetWindowAttributes(dpy, icon, &ia);
		XGetWindowAttributes(dpy, parent, &pa);
		printf("icon %s %dx%d+%d+%d bw %d; parent %s %dx%d+%d+%d override %d root %d\n", state(ia.map_state),
		       ia.width, ia.height, ia.x, ia.y, ia.border_width, parent == root ? "-" : state(pa.map_state),
		       pa.width, pa.height, pa.x, pa.y, pa.override_redirect, parent == root);
	}
	XCloseDisplay(dpy);
	return 0;
}
