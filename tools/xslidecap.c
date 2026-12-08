/* xslidecap: capture every position of a sliding window.
 *
 * Usage: xslidecap RES_NAME OUT_PREFIX TIMEOUT_MS
 *
 * Watches the root window's children for a mapped window whose WM_CLASS
 * res_name is RES_NAME (wmaker's pager is "wsmap"). Each time it is seen
 * at a new position, the server is grabbed (so nothing moves or paints
 * meanwhile), the root is read with XGetImage and written to
 * OUT_PREFIX-NN.png (RGB, as xcapture writes it), and "NN X Y" is printed.
 * Exits once the window is unmapped after having been seen, or after
 * TIMEOUT_MS. Meant to be used with slowsleep.so, which holds each step of
 * the slide long enough to be seen.
 */
#include <png.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>

static int shift_of(unsigned long mask)
{
	int s = 0;
	while (mask && !(mask & 1)) {
		mask >>= 1;
		s++;
	}
	return s;
}

static unsigned scale8(unsigned long v, unsigned long mask)
{
	unsigned long max = mask >> shift_of(mask);
	return max ? (unsigned)((v * 255 + max / 2) / max) : 0;
}

static void write_png(XImage *img, int w, int h, const char *path)
{
	FILE *f = fopen(path, "wb");
	if (!f) {
		perror(path);
		exit(1);
	}
	png_structp png = png_create_write_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
	png_infop info = png_create_info_struct(png);
	if (setjmp(png_jmpbuf(png))) {
		fprintf(stderr, "xslidecap: libpng error\n");
		exit(1);
	}
	png_init_io(png, f);
	png_set_IHDR(png, info, w, h, 8, PNG_COLOR_TYPE_RGB, PNG_INTERLACE_NONE,
		     PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
	png_write_info(png, info);
	png_bytep row = malloc((size_t)w * 3);
	int rs = shift_of(img->red_mask), gs = shift_of(img->green_mask), bs = shift_of(img->blue_mask);
	for (int y = 0; y < h; y++) {
		for (int x = 0; x < w; x++) {
			unsigned long p = XGetPixel(img, x, y);
			row[x * 3 + 0] = scale8((p & img->red_mask) >> rs, img->red_mask);
			row[x * 3 + 1] = scale8((p & img->green_mask) >> gs, img->green_mask);
			row[x * 3 + 2] = scale8((p & img->blue_mask) >> bs, img->blue_mask);
		}
		png_write_row(png, row);
	}
	png_write_end(png, NULL);
	png_destroy_write_struct(&png, &info);
	fclose(f);
	free(row);
}

static long now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static Window find(Display *dpy, Window root, const char *name)
{
	Window r, p, *kids = NULL, found = None;
	unsigned n = 0;

	if (!XQueryTree(dpy, root, &r, &p, &kids, &n))
		return None;
	for (unsigned i = 0; i < n && found == None; i++) {
		XClassHint ch;
		if (XGetClassHint(dpy, kids[i], &ch)) {
			if (ch.res_name && strcmp(ch.res_name, name) == 0)
				found = kids[i];
			XFree(ch.res_name);
			XFree(ch.res_class);
		}
	}
	if (kids)
		XFree(kids);
	return found;
}

static int ignore_errors(Display *dpy, XErrorEvent *ev)
{
	(void)dpy;
	(void)ev;
	return 0;
}

int main(int argc, char **argv)
{
	if (argc != 4) {
		fprintf(stderr, "usage: %s RES_NAME OUT_PREFIX TIMEOUT_MS\n", argv[0]);
		return 2;
	}
	Display *dpy = XOpenDisplay(NULL);
	if (!dpy) {
		fprintf(stderr, "xslidecap: cannot open display\n");
		return 1;
	}
	XSetErrorHandler(ignore_errors);
	Window root = DefaultRootWindow(dpy);
	XWindowAttributes ra;
	XGetWindowAttributes(dpy, root, &ra);
	long end = now_ms() + atol(argv[3]);
	Window win = None;
	int seen = 0, n = 0, lx = 0, ly = 0;

	while (now_ms() < end) {
		XWindowAttributes wa;
		if (win == None)
			win = find(dpy, root, argv[1]);
		if (win == None || !XGetWindowAttributes(dpy, win, &wa) || wa.map_state != IsViewable) {
			if (seen)
				break;
			win = None;
			continue;
		}
		if (seen && wa.x == lx && wa.y == ly)
			continue;
		XGrabServer(dpy);
		XGetWindowAttributes(dpy, win, &wa);
		XImage *img = XGetImage(dpy, root, 0, 0, ra.width, ra.height, AllPlanes, ZPixmap);
		XUngrabServer(dpy);
		XFlush(dpy);
		if (!img) {
			fprintf(stderr, "xslidecap: XGetImage failed\n");
			return 1;
		}
		char path[4096];
		snprintf(path, sizeof(path), "%s-%02d.png", argv[2], n);
		write_png(img, ra.width, ra.height, path);
		XDestroyImage(img);
		printf("%02d %d %d\n", n, wa.x, wa.y);
		fflush(stdout);
		seen = 1;
		lx = wa.x;
		ly = wa.y;
		n++;
	}
	XCloseDisplay(dpy);
	return 0;
}
