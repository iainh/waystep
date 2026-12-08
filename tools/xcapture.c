/*
 * xcapture: writes the root window of an X display to an RGB PNG.
 *
 * Usage: xcapture <display> <out.png>
 */
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <png.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int channel(unsigned long pixel, unsigned long mask)
{
	if (!mask)
		return 0;
	int shift = 0;
	while (!(mask & 1)) {
		mask >>= 1;
		shift++;
	}
	unsigned long v = (pixel >> shift) & mask;
	return (int)(v * 255 / mask);
}

int main(int argc, char **argv)
{
	if (argc != 3) {
		fprintf(stderr, "usage: xcapture <display> <out.png>\n");
		return 2;
	}
	Display *dpy = XOpenDisplay(argv[1]);
	if (!dpy) {
		fprintf(stderr, "xcapture: cannot open display %s\n", argv[1]);
		return 2;
	}
	Window root = DefaultRootWindow(dpy);
	XWindowAttributes wa;
	XGetWindowAttributes(dpy, root, &wa);
	XImage *im = XGetImage(dpy, root, 0, 0, wa.width, wa.height, AllPlanes, ZPixmap);
	if (!im) {
		fprintf(stderr, "xcapture: XGetImage failed\n");
		return 2;
	}

	unsigned char *buf = malloc((size_t)wa.width * wa.height * 3);
	if (!buf)
		return 2;
	for (int y = 0; y < wa.height; y++)
		for (int x = 0; x < wa.width; x++) {
			unsigned long p = XGetPixel(im, x, y);
			unsigned char *o = buf + ((size_t)y * wa.width + x) * 3;
			o[0] = channel(p, im->red_mask);
			o[1] = channel(p, im->green_mask);
			o[2] = channel(p, im->blue_mask);
		}

	png_image out;
	memset(&out, 0, sizeof out);
	out.version = PNG_IMAGE_VERSION;
	out.width = wa.width;
	out.height = wa.height;
	out.format = PNG_FORMAT_RGB;
	if (!png_image_write_to_file(&out, argv[2], 0, buf, 0, NULL)) {
		fprintf(stderr, "xcapture: %s: %s\n", argv[2], out.message);
		return 2;
	}
	printf("%s: %dx%d depth %d\n", argv[2], wa.width, wa.height, wa.depth);
	XDestroyImage(im);
	XCloseDisplay(dpy);
	return 0;
}
