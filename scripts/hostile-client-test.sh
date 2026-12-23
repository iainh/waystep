#!/bin/sh
# Runs waystep headless with clients that send values wlroots accepts but
# that are far outside what a real client sends (tools/wlproto hostile),
# and checks that waystep survives each one.
#
# Usage: scripts/hostile-client-test.sh [PREFIX]
#
# PREFIX is where waystep is installed (default: zig-out). Prints one line
# per check and exits 1 if any failed.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
PREFIX=${1:-$ROOT/zig-out}

if [ "${1:-}" != --inner ]; then
	[ -x "$PREFIX/bin/waystep" ] || { echo "missing $PREFIX/bin/waystep; run zig build" >&2; exit 2; }
	for t in wlproto wlsolid; do
		[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
	done
	TMP=$(mktemp -d "$ROOT/.amp/in/hostile.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	ours_home "$TMP/home"
	env -u DISPLAY HOME="$TMP/home" HOSTILE_TMP="$TMP" HOSTILE_CTL="$PREFIX/bin/waystepctl" \
		timeout 60 "$PREFIX/bin/waystep" --headless 640x480 \
		--system-fontconfig --no-xwayland -s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		grep -m 1 -A 12 panic "$TMP/waystep.log" >&2 || tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the checks finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	if [ ! -f "$TMP/finished" ]; then
		grep -m 1 -A 12 panic "$TMP/waystep.log" >&2 || true
		echo "FAIL the checks stopped early (did waystep crash?)"
		exit 1
	fi
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${HOSTILE_TMP:?}
CTL=${HOSTILE_CTL:?}
OUT=$TMP/out
: >"$OUT"
trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

# hostile NAME: runs `wlproto hostile NAME` until it is set up, then checks
# that waystep still answers.
hostile() {
	"$T/wlproto" hostile "$1" >"$TMP/$1" 2>&1 &
	P=$!
	i=0
	while ! grep -q ready "$TMP/$1" 2>/dev/null && [ $i -lt 50 ]; do
		i=$((i + 1))
		sleep 0.1
	done
	sleep 0.2
	alive "$1"
}

# alive NAME: records whether waystep still answers on its control socket.
alive() {
	if [ "$("$CTL" mods none 2>/dev/null)" = ok ]; then
		echo "ok   $1" >>"$OUT"
	else
		echo "FAIL $1: waystep stopped answering" >>"$OUT"
		exit 1
	fi
}

# 1. Subsurfaces at INT32_MAX and INT32_MIN, added to the window's place.
hostile subsurface
kill "$P"

# 2. A panel across the top whose margins are wider than the output.
hostile margins
kill "$P"

# 3. A framed window whose minimum size is INT32_MAX, tiled to the left
# half, whose bottom right corner is dragged: a tiled resize adds the
# frame to that minimum.
"$T/wlsolid" -g 200x150 -t big -Z 2147483647x2147483647 >/dev/null 2>&1 &
P=$!
sleep 0.5
"$CTL" wm action lhmaximize >/dev/null
sleep 0.3
set -- $("$CTL" wm geometry)
# The right end of the resizebar, below the titlebar and the client.
X=$(($1 + $3 - 2))
Y=$(($2 + $4 + 30))
"$CTL" motion $X $Y >/dev/null
"$CTL" button 1 press >/dev/null
"$CTL" motion $((X + 20)) $((Y + 10)) >/dev/null
"$CTL" motion $((X + 40)) $((Y + 20)) >/dev/null
"$CTL" button 1 release >/dev/null
alive "minsize: tiled resize"
kill "$P"

# 4. A window shaded by double-clicking its titlebar whose client then
# takes its titlebar away: by destroying its xdg-decoration, as a browser
# closing its window does, or by asking to be fullscreen.
for cmd in undecorate fullscreen; do
	mkfifo "$TMP/$cmd"
	"$T/wlsolid" -g 200x150 -t shaded -U <"$TMP/$cmd" >/dev/null 2>&1 &
	P=$!
	exec 3>"$TMP/$cmd"
	sleep 0.5
	set -- $("$CTL" wm geometry)
	"$CTL" motion $(($1 + 40)) $(($2 + 8)) >/dev/null
	"$CTL" button 1 click >/dev/null
	"$CTL" button 1 click >/dev/null
	sleep 1
	echo "$cmd" >&3
	sleep 0.3
	alive "shaded: $cmd"
	exec 3>&-
	kill "$P"
done

# 5. A panel on the right edge INT32_MAX wide, placed from that edge.
hostile layer-size
kill "$P"

# 6. A window whose geometry is at INT32_MIN, which wlroots keeps when it
# misses the surface, with a popup placed on the window's output.
hostile geometry
kill "$P"

# 7. A framed window turned 180 degrees and clipped to a geometry that
# ends at its buffer's edge: the source box comes back a hair below 0.
hostile transform
kill "$P"

: >"$TMP/finished"
