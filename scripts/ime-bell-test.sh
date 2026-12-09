#!/bin/sh
# Exercises waystep's input method relay (text-input-v3, input-method-v2)
# and system bell (xdg-system-bell-v1) with tools/wlime, headless.
#
# Usage: scripts/ime-bell-test.sh [PREFIX]
#
# PREFIX is an installed waystep to run (default: zig-out); give a build
# made with -Dleak-check so that memory left allocated at exit fails it.
# Runs waystep 640x480 with a fresh HOME and this script's checks as its
# startup command. Prints one line per check and exits 1 if any failed.
# Captures go to .amp/in/artifacts/ime-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl

if [ "${1:-}" != --inner ]; then
	PREFIX=${1:-$ROOT/zig-out}
	[ -x "$PREFIX/bin/waystep" ] || { echo "missing $PREFIX/bin/waystep; run zig build" >&2; exit 2; }
	[ -x "$T/wlime" ] && [ -x "$T/pngdiff" ] || { echo "missing tools/wlime or tools/pngdiff; run make -C tools" >&2; exit 2; }
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/ime.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home" "$TMP/bin"
	ours_home "$TMP/home"
	# BellMode = Sound runs canberra-gtk-play; this one records the call.
	printf '#!/bin/sh\necho "$*" >>"%s/sound"\n' "$TMP" >"$TMP/bin/canberra-gtk-play"
	chmod +x "$TMP/bin/canberra-gtk-play"
	env -u DISPLAY PATH="$TMP/bin:$PATH" HOME="$TMP/home" IME_TMP="$TMP" timeout 120 "$PREFIX/bin/waystep" --headless 640x480 \
		--system-fontconfig --no-xwayland -s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the checks finished" >&2
		exit 2
	fi
	bad=$(grep -E 'leaked|panic|Segmentation fault|reached unreachable' "$TMP/waystep.log" | head -5 || true)
	if [ -n "$bad" ]; then
		printf 'FAIL clean exit\n%s\n' "$bad" >>"$TMP/result"
	else
		echo "ok   clean exit" >>"$TMP/result"
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${IME_TMP:?}
OUT=$TMP/out
: >"$OUT"
PIDS=
trap 'kill $PIDS 2>/dev/null || true; "$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

check() { # check NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then
		echo "ok   $1" >>"$OUT"
	else
		printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >>"$OUT"
	fi
}

# wait_for FILE TEXT: up to 5 s for TEXT to appear in FILE.
wait_for() {
	i=0
	while ! grep -q "$2" "$1" 2>/dev/null; do
		i=$((i + 1))
		[ $i -lt 50 ] || return 1
		sleep 0.1
	done
}

capture() {
	"$CTL" capture "$ART/ime-$1.png" >/dev/null
}

# differs NAME A B X,Y,W,H: whether two captures differ in a region.
differs() {
	if "$T/pngdiff" "$ART/ime-$2.png" "$ART/ime-$3.png" --region "$4" >/dev/null; then echo same; else echo differs; fi
}

# 1. An application with a text field gets the keyboard; with no input
#    method its keys reach it directly.
"$T/wlime" app Alpha >"$TMP/app" 2>&1 &
APP=$!
PIDS="$PIDS $APP"
wait_for "$TMP/app" enter || true
"$CTL" key a >/dev/null
sleep 0.2
check "keys without an input method" "key 30 1" "$(grep '^key' "$TMP/app" | head -1)"

# 2. An input method starts: it is activated for the focused text input
#    and told its surrounding text and content type.
"$T/wlime" im >"$TMP/im" 2>&1 &
IM=$!
PIDS="$PIDS $IM"
wait_for "$TMP/im" "^rect" || true
check "activated" "activate" "$(grep -m1 '^activate' "$TMP/im" || true)"
check "surrounding text" "surrounding hello world 5 5" "$(grep -m1 '^surrounding' "$TMP/im" || true)"
check "content type" "content 2 0" "$(grep -m1 '^content' "$TMP/im" || true)"

# 3. Keys go to the input method's grab, not the application; its
#    preedit reaches the application.
: >"$TMP/app.keys"
grep -c '^key' "$TMP/app" >"$TMP/app.keys" || true
for k in n i h a o; do "$CTL" key $k >/dev/null; done
sleep 0.3
check "grabbed keys" "key 49|key 23|key 35|key 30|key 24" "$(grep '^key' "$TMP/im" | tr '\n' '|' | sed 's/|$//')"
check "app got no grabbed key" "$(cat "$TMP/app.keys")" "$(grep -c '^key' "$TMP/app" || true)"
check "preedit" "done preedit=nihao commit= delete=0,0" "$(grep '^done' "$TMP/app" | tail -1)"

# 4. The popup sits just below the text cursor (40,60 in the client,
#    2x18), and is told where the cursor is relative to itself.
capture popup
check "popup rect" "rect 0 -18 2 18" "$(grep '^rect' "$TMP/im" | tail -1)"

# 5. Return commits; BackSpace with no preedit deletes surrounding text.
"$CTL" key Return >/dev/null
sleep 0.2
check "commit" "done preedit= commit=IME:nihao delete=0,0" "$(grep '^done' "$TMP/app" | tail -1)"
"$CTL" key BackSpace >/dev/null
sleep 0.2
check "delete surrounding" "done preedit= commit= delete=1,0" "$(grep '^done' "$TMP/app" | tail -1)"

# 6. A second window takes the focus: the first text input leaves and the
#    input method is deactivated then activated for the new one.
"$T/wlime" app Beta 200 100 >"$TMP/app2" 2>&1 &
APP2=$!
PIDS="$PIDS $APP2"
wait_for "$TMP/app2" enter || true
sleep 0.3
check "first leaves" "leave" "$(grep -m1 '^leave' "$TMP/app" || true)"
check "reactivated" "activate deactivate activate" "$(grep '^activate$\|^deactivate$' "$TMP/im" | tr '\n' ' ' | sed 's/ $//')"
"$CTL" key x >/dev/null
sleep 0.2
check "preedit to the new window" "done preedit=x commit= delete=0,0" "$(grep '^done' "$TMP/app2" | tail -1)"
capture popup2

# 7. A second input method is unavailable.
"$T/wlime" im >"$TMP/im2" 2>&1 || true
check "second input method" "unavailable" "$(cat "$TMP/im2")"

# 7b. A popup that fits neither below nor above the cursor is moved up
#     and left to stay on the 640x480 screen: its right edge is the
#     screen's and its top is the screen's.
kill "$IM"
sleep 0.3
"$T/wlime" im 600x320 >"$TMP/im" 2>&1 &
IM=$!
PIDS="$PIDS $IM"
wait_for "$TMP/im" "^rect" || true
sleep 0.2
capture popup-edge
set -- $(grep '^rect' "$TMP/im" | tail -1)
# The cursor is at 200,100 in Beta's client: rect x is its distance from
# the popup's left edge at 40, rect y its height above the popup's top.
set -- $("$CTL" wm geometry) "$2" "$3"
check "popup kept on screen" "$(($1 + 1 + 200 - 40))" "$6"
# The popup's top is at 0, so rect y is the cursor's y on the screen:
# below the frame's top and the title bar.
check "popup moved up onto the screen" yes "$([ "$7" -gt "$(($2 + 100))" ] && echo yes || echo no)"

# 8. Without the input method, keys reach the application again.
kill "$IM"
sleep 0.3
"$CTL" key b >/dev/null
sleep 0.2
check "keys after the input method left" "key 48 1" "$(grep '^key' "$TMP/app2" | tail -2 | head -1)"
check "preedit cleared" "done preedit= commit= delete=0,0" "$(grep '^done' "$TMP/app2" | tail -1)"

# 9. Visual bell: Beta (focused) rings for its surface; Alpha rings for
#    its own (unfocused) surface; a ring without a surface flashes the
#    focused window. The captures are taken during the 150 ms flash.
sleep 0.3
capture bell-before
kill -USR1 "$APP2"
capture bell-beta
sleep 0.4
kill -USR1 "$APP"
capture bell-alpha
sleep 0.4
capture bell-after
"$CTL" wm geometry >"$TMP/geoB"
set -- $(cat "$TMP/geoB")
BX=$1 BY=$2 BW=$3
TB="$BX,$BY,$((BW + 2)),16"
check "bell flashes Beta's title bar" differs "$(differs x bell-before bell-beta "$TB")"
check "flash ends" same "$(differs x bell-before bell-after "0,0,640,480")"
# Alpha's title bar: find it by the whole-screen difference minus Beta's.
"$T/pngdiff" "$ART/ime-bell-before.png" "$ART/ime-bell-alpha.png" >"$TMP/alpha.diff" || true
check "Alpha's flash leaves Beta alone" same "$(differs x bell-before bell-alpha "$TB")"
check "Alpha's flash changes something" yes "$(grep -q ' 0 differing' "$TMP/alpha.diff" && echo no || echo yes)"
cp "$TMP/alpha.diff" "$ART/ime-bell-alpha.txt"

# 10. With no window, the whole screen flashes.
kill "$APP" "$APP2"
sleep 0.4
capture bell-empty-before
"$T/wlime" bell
capture bell-empty
check "screen flash" differs "$(differs x bell-empty-before bell-empty "0,0,640,480")"

# 11. BellMode = None: no flash, applied when the domain changes.
"$T/wlime" app Gamma >"$TMP/app3" 2>&1 &
APP3=$!
PIDS="$PIDS $APP3"
wait_for "$TMP/app3" enter || true
"$WM_WDWRITE" WindowMaker BellMode None
sleep 2.5
capture none-before
kill -USR1 "$APP3"
capture none-rang
check "BellMode None" same "$(differs x none-before none-rang "0,0,640,480")"
check "BellMode None is silent" "" "$(cat "$TMP/sound" 2>/dev/null)"

# 12. BellMode = Sound: the sound theme's bell plays, without a flash.
"$WM_WDWRITE" WindowMaker BellMode Sound
sleep 2.5
kill -USR1 "$APP3"
capture sound-rang
sleep 0.5
check "BellMode Sound" "-i bell -d waystep" "$(cat "$TMP/sound" 2>/dev/null)"
check "BellMode Sound does not flash" same "$(differs x none-before sound-rang "0,0,640,480")"
kill "$APP3"
