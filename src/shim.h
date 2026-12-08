/* C helpers for what translate-c cannot express (varargs, setjmp, signal
 * constants). Implemented in shim.c. */
#ifndef WAYSTEP_SHIM_H
#define WAYSTEP_SHIM_H

#include <stdint.h>

/* wlr_log_init with wlroots' default callback at the given verbosity. */
void ws_log_init(int verbosity);
/* _wlr_log(level, "%s", msg). */
void ws_log(int level, const char *msg);
/* Writes width x height pixels of 32-bit XRGB (stride bytes per row) to an
 * RGB PNG. Returns 0 on success. */
int ws_write_png_xrgb(const char *path, const uint32_t *pixels, int width, int height, int stride);
/* Reaps exited children from a SIGCHLD handler. Unlike SIG_IGN, the
 * disposition resets to default in programs this process executes. */
void ws_reap_children(void);
/* Runs `/bin/sh -c cmd` in a new session with default SIGCHLD handling.
 * Returns 0 once forked, -1 on failure. */
int ws_spawn(const char *cmd);

#endif
