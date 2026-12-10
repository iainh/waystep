#!/bin/sh
# Checks the strip beside a camera notch and the notch bar, headless.
#
# Usage: scripts/notch-test.sh
#
# Runs waystep on one 1728x1117 output at scale 2, a 16-inch MacBook Pro's
# panel, with OutputLayout giving it a 400x74 notch: a 37-pixel strip.
# Prints one line per check and exits 1 if any failed. Captures go to
# .amp/in/artifacts/notch-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl

if [ "${1:-}" != --inner ]; then
	[ -x "$ROOT/zig-out/bin/waystep" ] || { echo "missing zig-out/bin/waystep; run zig build" >&2; exit 2; }
	for t in wlproto wlsolid; do
		[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/notch.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	ours_home "$TMP/home"
	HOME="$TMP/home" "$WM_WDWRITE" WindowMaker OutputLayout '{ "HEADLESS-1" = { Notch = "400x74"; }; }'
	env -u DISPLAY HOME="$TMP/home" NOTCH_TMP="$TMP" timeout 120 "$ROOT/zig-out/bin/waystep" --headless 1728x1117@2 \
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
TMP=${NOTCH_TMP:?}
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
capture() { "$CTL" capture "$ART/notch-$1.png" >/dev/null; }
wd() { HOME="$TMP/home" "$WM_WDWRITE" WindowMaker "$1" "$2"; }
# The focused frame's top edge.
top() { "$CTL" wm geometry | awk '{ print $2 }'; }
# remax: maximizes the focused window again for the current strip.
remax() {
	"$CTL" wm action maximize >/dev/null
	sleep 0.2
	"$CTL" wm action maximize >/dev/null
	sleep 0.2
}

# 1. A new window is placed below the strip, and maximizes below it.
"$T/wlsolid" -g 400x300 -t "A window with a long title" -c ffffff >/dev/null 2>&1 &
W=$!
sleep 0.7
check "placed below the strip" yes "$([ "$(top)" -ge 37 ] && echo yes || echo "no: $(top)")"
"$CTL" wm action maximize >/dev/null
sleep 0.3
check "maximized below the strip" 37 "$(top)"
capture bar

# 2. A layer-shell panel in the strip shares it; a taller one wins.
"$T/wlproto" panel top 30 cc3333 >"$TMP/panel" 2>&1 &
P=$!
sleep 0.5
remax
check "30-pixel panel shares the strip" 37 "$(top)"
kill "$P"
"$T/wlproto" panel top 50 cc3333 >"$TMP/panel" 2>&1 &
P=$!
sleep 0.5
remax
check "50-pixel panel is taller" 50 "$(top)"
kill "$P"
sleep 0.3

# 3. NotchBar = NO keeps the strip empty but still reserved.
wd NotchBar NO
sleep 1
remax
check "no bar: strip kept" 37 "$(top)"
capture nobar
wd NotchBar YES

# 4. Notch = None gives the strip back.
wd OutputLayout '{ "HEADLESS-1" = { Notch = None; }; }'
sleep 1
remax
check "Notch = None" 0 "$(top)"
kill "$W"
exit 0
