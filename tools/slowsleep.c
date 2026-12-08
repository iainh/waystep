/* slowsleep.so: an LD_PRELOAD for the reference wmaker that stretches its
 * animation sleeps, so that each step of an animation (slide_windows and
 * the like, which sleep with wusleep -> nanosleep) stays on screen long
 * enough to capture.
 *
 * While the file named by $SLOWSLEEP_FILE exists and holds a number N,
 * every nanosleep shorter than 50 ms sleeps N milliseconds instead.
 * Without the file, sleeps are unchanged.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

int nanosleep(const struct timespec *req, struct timespec *rem)
{
	static int (*real)(const struct timespec *, struct timespec *);
	const char *path = getenv("SLOWSLEEP_FILE");
	struct timespec ts;

	if (!real)
		real = (int (*)(const struct timespec *, struct timespec *))dlsym(RTLD_NEXT, "nanosleep");
	if (path && req->tv_sec == 0 && req->tv_nsec < 50000000L) {
		FILE *f = fopen(path, "r");
		long ms;

		if (f) {
			if (fscanf(f, "%ld", &ms) == 1 && ms > 0) {
				ts.tv_sec = ms / 1000;
				ts.tv_nsec = (ms % 1000) * 1000000L;
				req = &ts;
			}
			fclose(f);
		}
	}
	return real(req, rem);
}
