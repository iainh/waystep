#!/bin/sh
# Captures real Window Maker 0.96.0 (deps/wmaker-prefix) running in a rootful
# Xwayland on a private weston, with a fresh HOME.
#
# Usage: scripts/ref-capture.sh <out.png> [width height] [hook]
#
# The hook, if given, must be executable. It runs with DISPLAY and HOME set
# once wmaker has started and the screen has settled; the capture is the
# frame the screen settles on afterwards. A blinking text cursor settles
# shown: its on phase (600 ms) is the only one long enough for two
# captures 0.3 s apart.
#
# Environment:
#   REF_HOME_SETUP  executable run with HOME set to the fresh home before
#                   wmaker starts (to seed ~/GNUstep files; $WM_CONFIG,
#                   $WM_STATE and $WM_CACHE name its directories)
#   REF_KEEP_HOME   directory to copy the session's home into afterwards
#   REF_PRELOAD     shared objects preloaded into wmaker only, separated by
#                   colons
#   SLOWSLEEP_FILE  passed to wmaker, for tools/slowsleep.so
#   REF_ENV         more NAME=VALUE words for wmaker's environment
#   ANIMCAP_DIR     passed to wmaker, for tools/animcap.so
set -eu

[ $# -ge 1 ] || { echo "usage: $0 <out.png> [width height] [hook]" >&2; exit 2; }
OUT=$1
W=${2:-1024}
H=${3:-768}
HOOK=${4:-}
case "$W$H" in *[!0-9]*|'') echo "bad size: ${W}x${H}" >&2; exit 2 ;; esac
[ -z "$HOOK" ] || [ -x "$HOOK" ] || { echo "hook not executable: $HOOK" >&2; exit 2; }

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
PREFIX=$ROOT/deps/wmaker-prefix
T=$ROOT/tools
[ -x "$PREFIX/bin/wmaker" ] || { echo "missing $PREFIX/bin/wmaker; run scripts/build-ref-wmaker.sh" >&2; exit 2; }
[ -x "$T/xcapture" ] || { echo "missing tools; run make -C tools" >&2; exit 2; }
: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR must be set}"

mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/refcap.XXXXXX")
WESTON_PID=
XW_PID=
WM_PID=

stop_group() {
	pid=$1
	[ -n "$pid" ] || return 0
	kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || return 0
	i=0
	while kill -0 "$pid" 2>/dev/null && [ $i -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
	kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
}

cleanup() {
	stop_group "$WM_PID"
	stop_group "$XW_PID"
	stop_group "$WESTON_PID"
	rm -rf "${TMP:?}"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# poll TRIES CMD...: runs CMD every 0.1 s until it succeeds.
poll() {
	n=$1
	shift
	while [ "$n" -gt 0 ]; do
		"$@" >/dev/null 2>&1 && return 0
		sleep 0.1
		n=$((n - 1))
	done
	return 1
}

# settle: captures every 0.3 s until two captures in a row are identical.
settle() {
	"$T/xcapture" "$DPY" "$TMP/settle-a.png" >/dev/null
	i=0
	while [ $i -lt 40 ]; do
		sleep 0.3
		"$T/xcapture" "$DPY" "$TMP/settle-b.png" >/dev/null
		cmp -s "$TMP/settle-a.png" "$TMP/settle-b.png" && return 0
		mv "$TMP/settle-b.png" "$TMP/settle-a.png"
		i=$((i + 1))
	done
	echo "warning: screen did not settle" >&2
}

# 1. A private weston. This weston has no headless backend; the pipewire
#    backend renders off screen.
SOCK=waystep-ref-$$
env -u DISPLAY -u WAYLAND_DISPLAY setsid weston --backend=pipewire --renderer=pixman \
	--socket="$SOCK" --width="$W" --height="$H" --no-config >"$TMP/weston.log" 2>&1 &
WESTON_PID=$!
poll 100 test -S "$XDG_RUNTIME_DIR/$SOCK" || { cat "$TMP/weston.log" >&2; echo "weston did not start" >&2; exit 1; }

# 2. Rootful Xwayland: the root window is exactly WxH at 0,0, depth 24.
env -u DISPLAY WAYLAND_DISPLAY="$SOCK" setsid Xwayland -geometry "${W}x${H}" -dpi 96 -nolisten tcp -noreset \
	-displayfd 3 3>"$TMP/displayfd" >"$TMP/xwayland.log" 2>&1 &
XW_PID=$!
poll 100 test -s "$TMP/displayfd" || { cat "$TMP/xwayland.log" >&2; echo "Xwayland did not start" >&2; exit 1; }
DPY=:$(head -n1 "$TMP/displayfd")

# 3. wmaker with a pristine environment and HOME (first run creates ~/GNUstep
#    through wmaker.inst).
mkdir "$TMP/home"
[ -z "${REF_HOME_SETUP:-}" ] || env HOME="$TMP/home" $(ref_home "$TMP/home") "$REF_HOME_SETUP"
SESSION_ENV="$(ref_home "$TMP/home") HOME=$TMP/home DISPLAY=$DPY PATH=$PREFIX/bin:/usr/bin:/bin LANG=C XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR"
WM_ENV=
if [ -n "${REF_PRELOAD:-}" ]; then
	PRE=
	IFS=:
	for so in $REF_PRELOAD; do PRE="$PRE${PRE:+:}$(realpath "$so")"; done
	unset IFS
	WM_ENV="LD_PRELOAD=$PRE"
fi
[ -z "${SLOWSLEEP_FILE:-}" ] || WM_ENV="$WM_ENV SLOWSLEEP_FILE=$SLOWSLEEP_FILE"
[ -z "${REF_ENV:-}" ] || WM_ENV="$WM_ENV $REF_ENV"
[ -z "${ANIMCAP_DIR:-}" ] || WM_ENV="$WM_ENV ANIMCAP_DIR=$ANIMCAP_DIR"
env -i $SESSION_ENV $WM_ENV setsid wmaker </dev/null >"$TMP/wmaker.log" 2>&1 &
WM_PID=$!
poll 150 env DISPLAY="$DPY" sh -c 'xprop -root _NET_SUPPORTING_WM_CHECK | grep -q "window id"' \
	|| { cat "$TMP/wmaker.log" >&2; echo "wmaker did not start" >&2; exit 1; }
settle

if [ -n "$HOOK" ]; then
	env -i $SESSION_ENV "$HOOK"
	settle
fi
cp "$TMP/settle-a.png" "$OUT"

if [ -n "${REF_KEEP_HOME:-}" ]; then
	stop_group "$WM_PID"
	WM_PID=
	mkdir -p "$REF_KEEP_HOME"
	cp -a "$TMP/home/." "$REF_KEEP_HOME/"
fi
