#!/bin/sh
# Checks the four-finger touchpad swipes, headless.
#
# Usage: scripts/gesture-test.sh
#
# Swipes through the control socket (waystepctl swipe) and checks where
# the focused window goes: four fingers down tile the windows on the
# pointer's head in a grid, and do it again to put them back. Window
# Maker's own maximize actions give the expected cells. Prints one line
# per check and exits 1 if any failed. Captures go to
# .amp/in/artifacts/gesture-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl

if [ "${1:-}" != --inner ]; then
	[ -x "$ROOT/zig-out/bin/waystep" ] || { echo "missing zig-out/bin/waystep; run zig build" >&2; exit 2; }
	[ -x "$T/wlsolid" ] || { echo "missing tools/wlsolid; run make -C tools" >&2; exit 2; }
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/gesture.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	ours_home "$TMP/home"
	env -u DISPLAY HOME="$TMP/home" GESTURE_TMP="$TMP" timeout 120 "$ROOT/zig-out/bin/waystep" --headless 1280x800 \
		--system-fontconfig --no-xwayland -s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the checks finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${GESTURE_TMP:?}
OUT=$TMP/out
: >"$OUT"
trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

check() { # check NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then
		echo "ok   $1" >>"$OUT"
	else
		printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >>"$OUT"
	fi
}
capture() { "$CTL" capture "$ART/gesture-$1.png" >/dev/null; }
# The focused window's frame position and client size.
geom() { "$CTL" wm geometry | awk '{ print $1, $2, $3, $4 }'; }
flags() { "$CTL" wm geometry | awk '{ print $5 }'; }
swipe() { "$CTL" swipe "$@" >/dev/null; sleep 0.6; }
action() { "$CTL" wm action "$1" >/dev/null; sleep 0.6; }

"$CTL" motion 400 300 >/dev/null

# 1. One window fills the area as maximizing does.
"$T/wlsolid" -g 400x300 -t one -c cc3333 >/dev/null 2>&1 &
sleep 0.7
start=$(geom)
action maximize
full=$(geom)
action maximize
swipe 4 0 300
check "one window fills the area" "$full" "$(geom)"
check "a tiled window is marked as in the grid" 1024 "$(flags)"
swipe 4 0 300
check "swiping down again restores it" "$start" "$(geom)"

# 2. With three, the focused one takes the top left quarter.
"$T/wlsolid" -g 300x200 -t two -c 33cc33 >/dev/null 2>&1 &
sleep 0.7
"$T/wlsolid" -g 350x250 -t three -c 3333cc >/dev/null 2>&1 &
sleep 0.7
start=$(geom)
action ltcmaximize
quarter=$(geom)
action ltcmaximize
check "the quarter action restored the window" "$start" "$(geom)"
swipe 4 0 300
check "the focused window takes the top left cell" "$quarter" "$(geom)"
capture tiled
swipe 4 0 300
check "swiping down again restores three" "$start" "$(geom)"

# 3. Swipes that are not four fingers down leave the windows alone.
swipe 3 0 300
check "three fingers go to the client" "$start" "$(geom)"
swipe 4 0 -300
check "four fingers up do not tile" "$start" "$(geom)"
swipe 4 0 50
check "a short swipe does not tile" "$start" "$(geom)"
swipe 4 0 300 cancel
check "a cancelled swipe does not tile" "$start" "$(geom)"
swipe 4 400 300
check "a mostly sideways swipe does not tile" "$start" "$(geom)"
capture untiled
