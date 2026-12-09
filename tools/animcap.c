/* animcap.so: an LD_PRELOAD for the reference wmaker that captures every
 * frame of its animations from inside wmaker itself.
 *
 * Window Maker draws its iconify animations with XOR on the root window
 * while it holds a server grab, so no other client can see them. This
 * library reads the root window over wmaker's own connection, which the
 * grab does not block, at the points where an animation shows a frame.
 *
 * $ANIMCAP_DIR names a directory. While $ANIMCAP_DIR/on exists, its first
 * word says when to capture:
 *   sleep  before every nanosleep shorter than 50 ms (wusleep between the
 *          steps of zoom, twist, flip, shade and slide animations)
 *   move   after every XMoveWindow (timer driven animations such as the
 *          application icon bounce)
 *   both   both
 * Each capture is written to $ANIMCAP_DIR/NNNN.png (RGB, as xcapture
 * writes it) and a line "NNNN sleep USEC" or "NNNN move X Y" is appended
 * to $ANIMCAP_DIR/log. Without the file nothing changes.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <png.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>

static Display *the_dpy;
static int counter;
static int busy;

Display *XOpenDisplay(const char *name)
{
	static Display *(*real)(const char *);
	Display *d;

	if (!real)
		real = (Display * (*)(const char *)) dlsym(RTLD_NEXT, "XOpenDisplay");
	d = real(name);
	if (!the_dpy)
		the_dpy = d;
	return d;
}

/* mode: 0 off, 1 sleep, 2 move, 3 both. */
static int mode(void)
{
	const char *dir = getenv("ANIMCAP_DIR");
	char path[4096], word[16] = "";
	FILE *f;

	if (!dir)
		return 0;
	snprintf(path, sizeof(path), "%s/on", dir);
	f = fopen(path, "r");
	if (!f)
		return 0;
	if (fscanf(f, "%15s", word) != 1)
		word[0] = 0;
	fclose(f);
	if (strcmp(word, "move") == 0)
		return 2;
	if (strcmp(word, "both") == 0)
		return 3;
	return 1;
}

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

static void capture(const char *what)
{
	const char *dir = getenv("ANIMCAP_DIR");
	char path[4096];
	Window root;
	XWindowAttributes ra;
	XImage *img;
	FILE *f;

	if (!the_dpy || busy)
		return;
	busy = 1;
	root = DefaultRootWindow(the_dpy);
	XGetWindowAttributes(the_dpy, root, &ra);
	img = XGetImage(the_dpy, root, 0, 0, ra.width, ra.height, AllPlanes, ZPixmap);
	if (!img) {
		busy = 0;
		return;
	}
	snprintf(path, sizeof(path), "%s/%04d.png", dir, counter);
	f = fopen(path, "wb");
	if (f) {
		png_structp png = png_create_write_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
		png_infop info = png_create_info_struct(png);
		png_bytep row = malloc((size_t)ra.width * 3);
		int rs = shift_of(img->red_mask), gs = shift_of(img->green_mask), bs = shift_of(img->blue_mask);

		if (setjmp(png_jmpbuf(png)) == 0) {
			png_init_io(png, f);
			png_set_compression_level(png, 1);
			png_set_IHDR(png, info, ra.width, ra.height, 8, PNG_COLOR_TYPE_RGB, PNG_INTERLACE_NONE,
				     PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
			png_write_info(png, info);
			for (int y = 0; y < ra.height; y++) {
				for (int x = 0; x < ra.width; x++) {
					unsigned long p = XGetPixel(img, x, y);
					row[x * 3 + 0] = scale8((p & img->red_mask) >> rs, img->red_mask);
					row[x * 3 + 1] = scale8((p & img->green_mask) >> gs, img->green_mask);
					row[x * 3 + 2] = scale8((p & img->blue_mask) >> bs, img->blue_mask);
				}
				png_write_row(png, row);
			}
			png_write_end(png, NULL);
		}
		png_destroy_write_struct(&png, &info);
		free(row);
		fclose(f);
	}
	XDestroyImage(img);
	snprintf(path, sizeof(path), "%s/log", dir);
	f = fopen(path, "a");
	if (f) {
		fprintf(f, "%04d %s\n", counter, what);
		fclose(f);
	}
	counter++;
	busy = 0;
}

int nanosleep(const struct timespec *req, struct timespec *rem)
{
	static int (*real)(const struct timespec *, struct timespec *);

	if (!real)
		real = (int (*)(const struct timespec *, struct timespec *))dlsym(RTLD_NEXT, "nanosleep");
	if (req->tv_sec == 0 && req->tv_nsec < 50000000L && (mode() & 1)) {
		char what[64];

		snprintf(what, sizeof(what), "sleep %ld", req->tv_nsec / 1000);
		capture(what);
	}
	return real(req, rem);
}

int XMoveWindow(Display *dpy, Window w, int x, int y)
{
	static int (*real)(Display *, Window, int, int);
	int r;

	if (!real)
		real = (int (*)(Display *, Window, int, int))dlsym(RTLD_NEXT, "XMoveWindow");
	r = real(dpy, w, x, y);
	if (dpy == the_dpy && (mode() & 2)) {
		char what[64];

		snprintf(what, sizeof(what), "move %d %d", x, y);
		capture(what);
	}
	return r;
}
