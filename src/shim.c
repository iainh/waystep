#include "shim.h"

#include <errno.h>
#include <png.h>
#include <signal.h>
#include <sys/wait.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <sys/wait.h>
#include <wlr/util/log.h>

void ws_log_init(int verbosity)
{
	wlr_log_init((enum wlr_log_importance)verbosity, NULL);
}

void ws_log(int level, const char *msg)
{
	_wlr_log((enum wlr_log_importance)level, "%s", msg);
}

int ws_write_png_xrgb(const char *path, const uint32_t *pixels, int width, int height, int stride)
{
	unsigned char *rgb = malloc((size_t)width * height * 3);
	if (!rgb)
		return -1;
	for (int y = 0; y < height; y++) {
		const uint32_t *row = (const uint32_t *)((const unsigned char *)pixels + (size_t)y * stride);
		for (int x = 0; x < width; x++) {
			unsigned char *o = rgb + ((size_t)y * width + x) * 3;
			o[0] = (row[x] >> 16) & 0xff;
			o[1] = (row[x] >> 8) & 0xff;
			o[2] = row[x] & 0xff;
		}
	}
	png_image img;
	memset(&img, 0, sizeof img);
	img.version = PNG_IMAGE_VERSION;
	img.width = width;
	img.height = height;
	img.format = PNG_FORMAT_RGB;
	int ok = png_image_write_to_file(&img, path, 0, rgb, 0, NULL);
	free(rgb);
	return ok ? 0 : -1;
}

static void reap_children(int sig)
{
	(void)sig;
	int saved = errno;
	while (waitpid(-1, NULL, WNOHANG) > 0)
		;
	errno = saved;
}

void ws_reap_children(void)
{
	/* Not SIG_IGN: children inherit that across exec, and Xwayland then
	 * cannot wait for xkbcomp. */
	struct sigaction sa = { .sa_handler = reap_children, .sa_flags = SA_RESTART | SA_NOCLDSTOP };
	sigemptyset(&sa.sa_mask);
	sigaction(SIGCHLD, &sa, NULL);
}

/* A child starts with no signals blocked: the event loop blocks the ones
 * it reads with signalfd, and exec would keep them blocked. */
static void child_signals(void)
{
	sigset_t none;
	sigemptyset(&none);
	sigprocmask(SIG_SETMASK, &none, NULL);
	signal(SIGCHLD, SIG_DFL);
}

int ws_spawn(const char *cmd)
{
	pid_t pid = fork();
	if (pid == 0) {
		child_signals();
		setsid();
		execl("/bin/sh", "/bin/sh", "-c", cmd, (char *)NULL);
		_exit(127);
	}
	return pid < 0 ? -1 : 0;
}

int ws_system(const char *cmd)
{
	int status = -1;
	/* The reaper must not take this child before waitpid does. */
	struct sigaction dfl = { .sa_handler = SIG_DFL }, old;
	sigemptyset(&dfl.sa_mask);
	sigaction(SIGCHLD, &dfl, &old);
	pid_t pid = fork();
	if (pid == 0) {
		child_signals();
		execl("/bin/sh", "/bin/sh", "-c", cmd, (char *)NULL);
		_exit(127);
	}
	if (pid > 0) {
		while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
			;
	}
	sigaction(SIGCHLD, &old, NULL);
	return pid < 0 ? -1 : status;
}

int ws_spawn_argv(char *const argv[])
{
	pid_t pid = fork();
	if (pid == 0) {
		child_signals();
		setsid();
		execvp(argv[0], argv);
		_exit(111);
	}
	return pid < 0 ? -1 : (int)pid;
}
