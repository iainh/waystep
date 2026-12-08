# waystep

A Zig 0.17.1 Wayland compositor on wlroots 0.20 that reimplements Window Maker
0.96.0 with pixel-for-pixel parity. Licence: GPL-2.0-or-later, like Window Maker.

## File safety (mandatory)

An earlier run deleted the user's whole home directory with `rm -rf "$TMP/home"`
after a heredoc ended early and left `$TMP` empty. To stop that happening again:

- Every shell script starts with `set -eu`, so an unset variable aborts it.
- Never pass a path built from a variable to `rm -rf` unless the variable is
  guarded: `rm -rf "${TMP:?}/home"`. Prefer `trap 'rm -rf "${TMP:?}"' EXIT`
  right after `TMP=$(mktemp -d ...)`.
- Create temporary directories only with `mktemp -d` under the repository's
  `.amp/in/` or under `/tmp`, and delete only what you created.
- Never write to, or delete anything in, the real `$HOME` outside this
  repository. Run both window managers with a temporary `HOME` in every test.
- Write multi-line scripts to a file with `create_file` and run the file;
  do not pass long heredocs inline to a shell command.
- Commit often. Unpushed work exists only on this one disk.
