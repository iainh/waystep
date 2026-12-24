#!/bin/sh
# Checks the four-finger touchpad swipes, headless.
#
# Usage: scripts/gesture-test.sh
#
# Swipes through the control socket (waystepctl swipe) and checks where
# the focused window goes: four fingers down tile the windows on the
# pointer's head in a grid, and down again or up put them back; Window
# Maker's own maximize actions give the expected cells. Four fingers up
# open the overview, as the window overview key does, where clicking a
# thumbnail, or choosing it with the arrow keys and pressing Return,
# focuses its window, and four fingers down close it. Sideways swipes
# change workspace, and the swipe actions and the overview and tiling
# keys follow their settings. Prints one line per check and exits 1 if
# any failed. Captures go to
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
swipe 4 0 40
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
swipe 4 0 -300
check "swiping up restores three" "$start" "$(geom)"
check "swiping up to restore does not open the overview" closed "$("$CTL" overview)"

# 3. Swipes that are not four fingers down leave the windows alone.
swipe 3 0 300
check "three fingers go to the client" "$start" "$(geom)"
swipe 4 0 -300
check "four fingers up do not tile" "$start" "$(geom)"
"$CTL" overview close >/dev/null
sleep 0.6
swipe 4 0 20
check "a short swipe does not tile" "$start" "$(geom)"
swipe 4 0 300 cancel
check "a cancelled swipe does not tile" "$start" "$(geom)"
capture untiled

# 4. Four fingers up open the overview of the three windows.
ov() { "$CTL" overview; }
swipe 3 0 -300
check "three fingers up do not open the overview" closed "$(ov)"
swipe 4 0 -300
check "four fingers up show three thumbnails" 3 "$(ov | tr ',' '\n' | grep -c .)"
capture overview
# Every thumbnail is smaller than its window and on the screen.
check "thumbnails fit on the screen" yes "$(ov | tr ',' '\n' | awk '
	$7 > $3 || $8 > $4 || $5 < 0 || $6 < 0 || $5 + $7 > 1280 || $6 + $8 > 800 { bad = 1 }
	END { print bad ? "no" : "yes" }')"

# Clicking a window that is not focused focuses it.
focused=$(geom | awk '{ print $1, $2 }')
pick=$(ov | tr ',' '\n' | awk -v f="$focused" '$1 " " $2 != f { print; exit }')
cx=$(echo "$pick" | awk '{ print $5 + int($7 / 2) }')
cy=$(echo "$pick" | awk '{ print $6 + int($8 / 2) }')
"$CTL" motion "$cx" "$cy" >/dev/null
sleep 0.1
capture overview-hover
"$CTL" button 1 click >/dev/null
sleep 0.6
check "a click closes the overview" closed "$(ov)"
check "the clicked window is focused" "$(echo "$pick" | awk '{ print $1, $2 }')" "$(geom | awk '{ print $1, $2 }')"
capture chosen

# The arrow keys start from the focused window and move between the
# others; Return focuses the one chosen.
"$CTL" motion 1279 799 >/dev/null
swipe 4 0 -300
check "nothing is chosen at first" none "$("$CTL" overview chosen)"
focused=$(geom | awk '{ print $1, $2 }')
"$CTL" key Left >/dev/null
check "the first arrow chooses the focused window" "$focused" "$("$CTL" overview chosen)"
for k in Left Right Down Up; do
	[ "$("$CTL" overview chosen)" = "$focused" ] || break
	"$CTL" key "$k" >/dev/null
done
chosen=$("$CTL" overview chosen)
check "an arrow moves to another window" yes "$([ "$chosen" != "$focused" ] && echo yes || echo no)"
capture overview-keys
"$CTL" key Return >/dev/null
sleep 0.6
check "Return closes the overview" closed "$(ov)"
check "Return focuses the chosen window" "$chosen" "$(geom | awk '{ print $1, $2 }')"

# Escape and another swipe close it and leave the focus alone.
start=$(geom)
swipe 4 0 -300
"$CTL" key Escape >/dev/null
sleep 0.6
check "Escape closes the overview" closed "$(ov)"
check "Escape keeps the focus" "$start" "$(geom)"
"$CTL" key XF86LaunchA >/dev/null
check "the window overview key opens the overview" 3 "$(ov | tr ',' '\n' | grep -c .)"
"$CTL" key XF86LaunchA >/dev/null
sleep 0.6
check "the window overview key closes the overview" closed "$(ov)"
check "the window overview key keeps the focus" "$start" "$(geom)"
swipe 4 0 -300
swipe 4 0 -300
check "swiping up again keeps the overview" 3 "$(ov | tr ',' '\n' | grep -c .)"
swipe 4 0 300
check "swiping down closes the overview" closed "$(ov)"
check "closing by swiping does not tile" "$start" "$(geom)"

# 5. A window closing while it shows leaves the rest; a new output closes it.
"$T/wlsolid" -g 300x200 -t four -c cccc33 >/dev/null 2>&1 &
FOUR=$!
sleep 0.7
swipe 4 0 -300
check "four thumbnails" 4 "$(ov | tr ',' '\n' | grep -c .)"
kill "$FOUR"
sleep 0.5
check "a closed window's thumbnail goes" 3 "$(ov | tr ',' '\n' | grep -c .)"
"$CTL" output add 800x600 >/dev/null
sleep 0.5
check "a new output closes the overview" closed "$(ov)"

# 6. A window that cannot resize takes a cell too, keeping its size.
"$T/wlsolid" -g 200x150 -F 200x150 -t fixed -c cc33cc >/dev/null 2>&1 &
sleep 0.7
start=$(geom)
swipe 4 0 300
check "a fixed-size window is tiled" 1024 "$(flags)"
check "a fixed-size window keeps its size" "200 150" "$(geom | awk '{ print $3, $4 }')"
check "a fixed-size window moves to its cell" yes "$([ "$(geom)" != "$start" ] && echo yes || echo no)"
capture tiled-fixed
swipe 4 0 -300
check "a fixed-size window goes back" "$start" "$(geom)"

# 7. Four fingers sideways change workspace, and each direction's action
# and the overview and tiling keys are settings.
WDWRITE=$ROOT/zig-out/bin/waystep-wdwrite
set_option() { "$WDWRITE" Settings "$1" "$2"; sleep 1.2; }
ws() { "$CTL" workspace | awk '{ print $1 }'; }
"$CTL" workspace new >/dev/null
"$CTL" workspace switch 1 >/dev/null
sleep 0.6
swipe 4 -400 30
check "four fingers left go to the next workspace" 2 "$(ws)"
swipe 4 400 30
check "four fingers right go to the previous workspace" 1 "$(ws)"
start=$(geom)
swipe 4 -400 300
check "a mostly sideways swipe changes workspace" 2 "$(ws)"
"$CTL" workspace switch 1 >/dev/null
sleep 0.6
check "a sideways swipe does not tile" "$start" "$(geom)"
set_option SwipeLeftAction None
swipe 4 -400 30
check "a swipe set to None does nothing" 1 "$(ws)"
set_option SwipeDownAction Overview
swipe 4 0 300
check "SwipeDownAction Overview opens the overview" yes "$([ "$(ov)" != closed ] && echo yes || echo no)"
swipe 4 0 300
check "the swipe that opened it keeps it" yes "$([ "$(ov)" != closed ] && echo yes || echo no)"
swipe 4 400 30
sleep 0.6
check "a swipe that does something else closes it" closed "$(ov)"
check "closing it with a workspace swipe stays on the workspace" 1 "$(ws)"
set_option OverviewKey F5
"$CTL" key XF86LaunchA >/dev/null
check "the old overview key no longer opens it" closed "$(ov)"
"$CTL" key F5 >/dev/null
check "OverviewKey opens the overview" yes "$([ "$(ov)" != closed ] && echo yes || echo no)"
"$CTL" key F5 >/dev/null
sleep 0.6
check "OverviewKey closes the overview" closed "$(ov)"
set_option TileWindowsKey '"Mod4+t"'
"$CTL" mods logo >/dev/null
"$CTL" key t >/dev/null
"$CTL" mods none >/dev/null
sleep 0.6
check "TileWindowsKey tiles the windows" 1024 "$(flags)"
