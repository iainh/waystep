/*
 * pngdiff: compares two PNG images pixel by pixel (RGB; alpha is ignored).
 *
 * Usage: pngdiff a.png b.png [diff.png] [--region X,Y,W,H] [--mask X,Y,W,H]...
 *               [--downscale N [--tolerance T]]
 *
 * --mask leaves a rectangle out, such as dead space between heads.
 * --downscale N compares a with b reduced N times by averaging each NxN
 * block, for a capture at scale N against one at scale 1; channels may
 * then differ by up to T (default 0).
 *
 * Prints "region X,Y WxH: N differing pixels" (with the bounding box of the
 * differences when N > 0) and the first 20 differing pixels. diff.png shows
 * matching pixels dimmed and differing ones in red. Exit status: 0 identical,
 * 1 different, 2 error.
 */
#include <png.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static unsigned char *load(const char *path, unsigned *w, unsigned *h)
{
	png_image img;
	memset(&img, 0, sizeof img);
	img.version = PNG_IMAGE_VERSION;
	if (!png_image_begin_read_from_file(&img, path)) {
		fprintf(stderr, "pngdiff: %s: %s\n", path, img.message);
		return NULL;
	}
	img.format = PNG_FORMAT_RGB;
	unsigned char *buf = malloc(PNG_IMAGE_SIZE(img));
	if (!buf || !png_image_finish_read(&img, NULL, buf, 0, NULL)) {
		fprintf(stderr, "pngdiff: %s: %s\n", path, img.message);
		free(buf);
		return NULL;
	}
	*w = img.width;
	*h = img.height;
	return buf;
}

int main(int argc, char **argv)
{
	const char *a_path = NULL, *b_path = NULL, *diff_path = NULL;
	long rx = 0, ry = 0, rw = -1, rh = -1;
	long masks[16][4];
	int nmasks = 0;
	long down = 1, tol = 0;

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--region") && i + 1 < argc) {
			if (sscanf(argv[++i], "%ld,%ld,%ld,%ld", &rx, &ry, &rw, &rh) != 4 || rx < 0 || ry < 0 || rw < 0 || rh < 0) {
				fprintf(stderr, "pngdiff: bad region %s\n", argv[i]);
				return 2;
			}
		} else if (!strcmp(argv[i], "--mask") && i + 1 < argc && nmasks < 16) {
			long *m = masks[nmasks++];
			if (sscanf(argv[++i], "%ld,%ld,%ld,%ld", &m[0], &m[1], &m[2], &m[3]) != 4) {
				fprintf(stderr, "pngdiff: bad mask %s\n", argv[i]);
				return 2;
			}
		} else if (!strcmp(argv[i], "--downscale") && i + 1 < argc) {
			down = atol(argv[++i]);
			if (down < 1) {
				fprintf(stderr, "pngdiff: bad downscale %s\n", argv[i]);
				return 2;
			}
		} else if (!strcmp(argv[i], "--tolerance") && i + 1 < argc) {
			tol = atol(argv[++i]);
		} else if (!a_path)
			a_path = argv[i];
		else if (!b_path)
			b_path = argv[i];
		else if (!diff_path)
			diff_path = argv[i];
		else {
			fprintf(stderr, "usage: pngdiff a.png b.png [diff.png] [--region X,Y,W,H]\n");
			return 2;
		}
	}
	if (!b_path) {
		fprintf(stderr, "usage: pngdiff a.png b.png [diff.png] [--region X,Y,W,H]\n");
		return 2;
	}

	unsigned aw, ah, bw, bh;
	unsigned char *a = load(a_path, &aw, &ah);
	if (!a)
		return 2;
	unsigned char *b = load(b_path, &bw, &bh);
	if (!b)
		return 2;
	if (down > 1) {
		/* Average each down x down block of b. */
		if (bw != aw * down || bh != ah * down) {
			printf("size differs: %ux%u vs %ux%u / %ld\n", aw, ah, bw, bh, down);
			return 1;
		}
		unsigned char *r = malloc((size_t)aw * ah * 3);
		if (!r)
			return 2;
		for (unsigned y = 0; y < ah; y++)
			for (unsigned x = 0; x < aw; x++)
				for (int k = 0; k < 3; k++) {
					long sum = 0;
					for (long j = 0; j < down; j++)
						for (long i = 0; i < down; i++)
							sum += b[(((size_t)(y * down + j)) * bw + x * down + i) * 3 + k];
					r[((size_t)y * aw + x) * 3 + k] = (unsigned char)((sum + down * down / 2) / (down * down));
				}
		free(b);
		b = r;
		bw = aw;
		bh = ah;
	}
	if (aw != bw || ah != bh) {
		printf("size differs: %ux%u vs %ux%u\n", aw, ah, bw, bh);
		return 1;
	}
	if (rw < 0) {
		rw = aw;
		rh = ah;
	}
	if (rx + rw > (long)aw || ry + rh > (long)ah) {
		fprintf(stderr, "pngdiff: region outside the %ux%u image\n", aw, ah);
		return 2;
	}

	unsigned char *d = diff_path ? malloc((size_t)aw * ah * 3) : NULL;
	long count = 0, x0 = 0, y0 = 0, x1 = 0, y1 = 0;
	char shown[20][64];
	int nshown = 0;

	for (unsigned y = 0; y < ah; y++)
		for (unsigned x = 0; x < aw; x++) {
			size_t o = ((size_t)y * aw + x) * 3;
			int inside = (long)x >= rx && (long)x < rx + rw && (long)y >= ry && (long)y < ry + rh;
			for (int m = 0; m < nmasks && inside; m++)
				if ((long)x >= masks[m][0] && (long)x < masks[m][0] + masks[m][2] &&
				    (long)y >= masks[m][1] && (long)y < masks[m][1] + masks[m][3])
					inside = 0;
			int differs = 0;
			for (int k = 0; k < 3 && inside; k++)
				if (abs(a[o + k] - b[o + k]) > tol)
					differs = 1;
			if (d) {
				if (differs) {
					d[o] = 255;
					d[o + 1] = 0;
					d[o + 2] = 0;
				} else {
					for (int k = 0; k < 3; k++)
						d[o + k] = a[o + k] / 3;
				}
			}
			if (!differs)
				continue;
			if (count == 0) {
				x0 = x1 = x;
				y0 = y1 = y;
			} else {
				if ((long)x < x0) x0 = x;
				if ((long)x > x1) x1 = x;
				if ((long)y < y0) y0 = y;
				if ((long)y > y1) y1 = y;
			}
			if (nshown < 20)
				snprintf(shown[nshown++], sizeof shown[0], "  (%u,%u): a=%02x%02x%02x b=%02x%02x%02x", x, y,
					 a[o], a[o + 1], a[o + 2], b[o], b[o + 1], b[o + 2]);
			count++;
		}

	if (count == 0)
		printf("region %ld,%ld %ldx%ld: 0 differing pixels\n", rx, ry, rw, rh);
	else
		printf("region %ld,%ld %ldx%ld: %ld differing pixels, bbox %ld,%ld %ldx%ld (to %ld,%ld)\n", rx, ry, rw, rh,
		       count, x0, y0, x1 - x0 + 1, y1 - y0 + 1, x1, y1);
	for (int i = 0; i < nshown; i++)
		puts(shown[i]);

	if (d) {
		png_image out;
		memset(&out, 0, sizeof out);
		out.version = PNG_IMAGE_VERSION;
		out.width = aw;
		out.height = ah;
		out.format = PNG_FORMAT_RGB;
		if (!png_image_write_to_file(&out, diff_path, 0, d, 0, NULL)) {
			fprintf(stderr, "pngdiff: %s: %s\n", diff_path, out.message);
			return 2;
		}
	}
	return count ? 1 : 0;
}
