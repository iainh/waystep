/*
 * xdndsend: drops file URIs at a point of the screen with XDND, for the
 * Dock drop parity tests.
 *
 * Usage: xdndsend X Y URI...
 *
 * Finds the top-level window at (X, Y); when it is XdndAware, sends it
 * (or the window its XdndProxy names, keeping the target in the message)
 * XdndEnter with text/uri-list, then XdndPosition, and waits for its
 * XdndStatus. If the target accepts, it sends XdndDrop, hands over the
 * URIs (one per line, CRLF-separated) when the target converts
 * XdndSelection, and waits for XdndFinished; otherwise it sends
 * XdndLeave. Prints one line telling how far it got: "no target",
 * "not aware", "refused", "dropped" (without XdndFinished) or "finished".
 */
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static Display *dpy;

static long now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* The next event within ms milliseconds; 0 on timeout. */
static int next_event(XEvent *ev, int ms)
{
	long end = now_ms() + ms;
	while (!XPending(dpy)) {
		long left = end - now_ms();
		if (left <= 0)
			return 0;
		struct pollfd pfd = { .fd = ConnectionNumber(dpy), .events = POLLIN };
		poll(&pfd, 1, (int)left);
	}
	XNextEvent(dpy, ev);
	return 1;
}

static Window send_to;

static void send_message(Window to, Atom type, long l0, long l1, long l2, long l3, long l4)
{
	XEvent ev;
	memset(&ev, 0, sizeof ev);
	ev.xclient.type = ClientMessage;
	ev.xclient.window = to;
	ev.xclient.message_type = type;
	ev.xclient.format = 32;
	ev.xclient.data.l[0] = l0;
	ev.xclient.data.l[1] = l1;
	ev.xclient.data.l[2] = l2;
	ev.xclient.data.l[3] = l3;
	ev.xclient.data.l[4] = l4;
	XSendEvent(dpy, send_to ? send_to : to, False, NoEventMask, &ev);
	XFlush(dpy);
}

int main(int argc, char **argv)
{
	if (argc < 4) {
		fprintf(stderr, "usage: xdndsend X Y URI...\n");
		return 2;
	}
	int x = atoi(argv[1]), y = atoi(argv[2]);
	dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "xdndsend: cannot open display\n");
		return 1;
	}
	Window root = DefaultRootWindow(dpy);
	Atom aware = XInternAtom(dpy, "XdndAware", False);
	Atom enter = XInternAtom(dpy, "XdndEnter", False);
	Atom position = XInternAtom(dpy, "XdndPosition", False);
	Atom status = XInternAtom(dpy, "XdndStatus", False);
	Atom leave = XInternAtom(dpy, "XdndLeave", False);
	Atom drop = XInternAtom(dpy, "XdndDrop", False);
	Atom finished = XInternAtom(dpy, "XdndFinished", False);
	Atom selection = XInternAtom(dpy, "XdndSelection", False);
	Atom copy = XInternAtom(dpy, "XdndActionCopy", False);
	Atom uri_list = XInternAtom(dpy, "text/uri-list", False);

	char *data = NULL;
	size_t len = 0;
	for (int i = 3; i < argc; i++) {
		size_t n = strlen(argv[i]);
		data = realloc(data, len + n + 3);
		memcpy(data + len, argv[i], n);
		len += n;
		data[len++] = '\r';
		data[len++] = '\n';
	}

	Window src = XCreateSimpleWindow(dpy, root, 0, 0, 1, 1, 0, 0, 0);
	Window target = None;
	int tx, ty;
	XTranslateCoordinates(dpy, root, root, x, y, &tx, &ty, &target);
	if (target == None) {
		puts("no target");
		return 0;
	}
	Atom type;
	int format;
	unsigned long count, rest;
	unsigned char *prop = NULL;
	if (XGetWindowProperty(dpy, target, aware, 0, 1, False, XA_ATOM, &type, &format, &count, &rest, &prop) != Success ||
	    type != XA_ATOM || count == 0) {
		puts("not aware");
		return 0;
	}
	long version = *(long *)prop;
	XFree(prop);
	if (version > 5)
		version = 5;

	/* XdndProxy, as GTK and Qt sources follow it: messages go to the
	 * proxy, still naming the target. */
	Window dest = target;
	Atom proxy = XInternAtom(dpy, "XdndProxy", False);
	prop = NULL;
	if (XGetWindowProperty(dpy, target, proxy, 0, 1, False, XA_WINDOW, &type, &format, &count, &rest, &prop) == Success &&
	    type == XA_WINDOW && count == 1)
		dest = *(Window *)prop;
	if (prop)
		XFree(prop);

	send_to = dest;
	XSetSelectionOwner(dpy, selection, src, CurrentTime);
	send_message(target, enter, (long)src, version << 24, (long)uri_list, 0, 0);
	send_message(target, position, (long)src, 0, ((long)x << 16) | y, CurrentTime, (long)copy);
	int accepted = -1;
	XEvent ev;
	while (accepted < 0 && next_event(&ev, 1500))
		if (ev.type == ClientMessage && ev.xclient.message_type == status)
			accepted = ev.xclient.data.l[1] & 1;
	if (accepted != 1) {
		send_message(target, leave, (long)src, 0, 0, 0, 0);
		puts("refused");
		return 0;
	}
	send_message(target, drop, (long)src, 0, CurrentTime, 0, 0);
	while (next_event(&ev, 3000)) {
		if (ev.type == SelectionRequest) {
			XSelectionRequestEvent *r = &ev.xselectionrequest;
			XEvent reply;
			memset(&reply, 0, sizeof reply);
			reply.xselection.type = SelectionNotify;
			reply.xselection.requestor = r->requestor;
			reply.xselection.selection = r->selection;
			reply.xselection.target = r->target;
			reply.xselection.time = r->time;
			reply.xselection.property = None;
			if (r->target == uri_list && r->property != None) {
				XChangeProperty(dpy, r->requestor, r->property, uri_list, 8, PropModeReplace,
						(unsigned char *)data, (int)len);
				reply.xselection.property = r->property;
			}
			XSendEvent(dpy, r->requestor, False, NoEventMask, &reply);
			XFlush(dpy);
		} else if (ev.type == ClientMessage && ev.xclient.message_type == finished) {
			puts("finished");
			return 0;
		}
	}
	puts("dropped");
	return 0;
}
