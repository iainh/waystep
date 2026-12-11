#!/bin/sh
# Exercises the panels' text fields headless: a held key repeating,
# selecting with the mouse and the keyboard, and the clipboard and primary
# selection to and from a Wayland client (wl-copy and wl-paste).
#
# Usage: scripts/textfield-test.sh
#
# Runs waystep 640x480 with a fresh HOME and the checks as its startup
# command. Prints one line per check and exits 1 if any failed. Captures
# go to .amp/in/artifacts/textfield-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl

if [ "${1:-}" != --inner ]; then
	[ -x "$ROOT/zig-out/bin/waystep" ] || { echo "missing zig-out/bin/waystep; run zig build" >&2; exit 2; }
	for t in wl-copy wl-paste; do
		command -v "$t" >/dev/null || { echo "missing $t (wl-clipboard)" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/textfield.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	ours_home "$TMP/home"
	env -u DISPLAY HOME="$TMP/home" TF_TMP="$TMP" timeout 120 "$ROOT/zig-out/bin/waystep" --headless 640x480 \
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
TMP=${TF_TMP:?}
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

ctl() { "$CTL" "$@" >/dev/null; }
ctrl() { ctl mods ctrl; ctl key "$1"; ctl mods none; }

# The field's text, read back through the clipboard: select all, copy,
# then the Escape-free End drops the selection again.
field() {
	ctrl a
	ctrl c
	sleep 0.1
	wl-paste --no-newline 2>/dev/null || true
	ctl key End
}

# The Run dialog's field on a 640x480 screen. The panel is scaled by the
# system font's metrics (WMScaleX and WMScaleY), so the field moves with
# the installed fonts: x 320 is always inside it, about x 200 to 440, and
# step 3 finds a row inside it.
X=320
Y=
click() { ctl motion "$1" $Y; ctl button "${2:-1}" click; }

ctl dialog run
sleep 0.3

# 1. A held key repeats after the keyboard's delay (600 ms) at its rate
# (25 per second): about 1 + 15 characters in 1.2 s, none after release.
ctl key a press
sleep 1.2
ctl key a release
sleep 0.3
n=$(field | wc -c)
if [ "$n" -ge 10 ] && [ "$n" -le 22 ]; then check "held key repeats" ok ok; else check "held key repeats" "10 to 22 characters" "$n"; fi
m=$(field | wc -c)
check "repeat stops on release" "$n" "$m"

# 2. Shift with the cursor keys, then typing replaces the selection.
ctrl a
ctl key BackSpace
ctl type hello world
ctl mods shift
for _ in 1 2 3 4 5; do ctl key Left; done
ctl mods none
check "shift-left selects into the primary selection" "world" "$(wl-paste --primary --no-newline 2>/dev/null)"
ctl capture "$ART/textfield-shift.png"
ctl type there
check "typing replaces the selection" "hello there" "$(field)"
ctl mods shift
ctl key Home
ctl mods none
check "shift-home selects to the start" "hello there" "$(wl-paste --primary --no-newline 2>/dev/null)"
ctl key End

# 3. The field's rows are those where a triple click selects all of
# "hello there"; use the middle one. Above the OK button only.
first=
last=
wl-copy --primary --clear
y=250
while [ $y -le 296 ]; do
	sleep 0.6
	ctl motion $X $y
	for _ in 1 2 3; do ctl button 1 click; done
	sleep 0.1
	if [ "$(wl-paste --primary --no-newline 2>/dev/null)" = "hello there" ]; then
		first=${first:-$y}
		last=$y
	fi
	# Drop the selection, which the next row would otherwise inherit.
	ctl key End
	wl-copy --primary --clear
	y=$((y + 3))
done
if [ -z "$first" ]; then
	check "the field is found" "a row between 250 and 296" "none"
	exit 0
fi
Y=$(((first + last) / 2))

# Double click selects a word, triple click everything.
sleep 0.6
click 240
click 240
sleep 0.1
check "double click selects the word" "there" "$(wl-paste --primary --no-newline 2>/dev/null)"
ctl capture "$ART/textfield-double.png"
sleep 0.6
click 205
click 205
click 205
sleep 0.1
check "triple click selects the field" "hello there" "$(wl-paste --primary --no-newline 2>/dev/null)"

# 4. Dragging from after the text back into it selects a suffix;
# dragging past the left edge selects to the start.
sleep 0.6
ctl motion $X $Y
ctl button 1 press
ctl motion 240 $Y
ctl motion 222 $Y
ctl capture "$ART/textfield-drag.png"
ctl button 1 release
sel=$(wl-paste --primary --no-newline 2>/dev/null || true)
case $sel in
*there) [ "$sel" != "hello there" ] && check "drag selects a suffix" ok ok || check "drag selects a suffix" "a suffix" "$sel" ;;
*) check "drag selects a suffix" "a suffix ending there" "$sel" ;;
esac
sleep 0.6
ctl motion $X $Y
ctl button 1 press
ctl motion 20 $Y
ctl button 1 release
check "drag past the edge selects to the start" "hello there" "$(wl-paste --primary --no-newline 2>/dev/null)"

# 5. Copy from the field into a client, cut, and paste from a client.
ctl key End
ctl mods shift
for _ in 1 2 3 4 5; do ctl key Left; done
ctl mods none
ctrl c
sleep 0.1
check "control-c copies to a client" "there" "$(wl-paste --no-newline 2>/dev/null)"
ctrl x
sleep 0.1
check "control-x puts the cut text on the clipboard" "there" "$(wl-paste --no-newline 2>/dev/null)"
check "control-x cuts" "hello " "$(field)"
# wl-copy guesses the type from the content, and offers a lone X as
# application/octet-stream, which a text field rightly does not paste.
printf 'from client\n' | wl-copy --type text/plain
sleep 0.2
ctrl v
sleep 0.3
check "control-v pastes a client's clipboard" "hello from client" "$(field)"
printf 'X' | wl-copy --type text/plain
sleep 0.2
ctl mods shift
ctl key Insert
ctl mods none
sleep 0.3
check "shift-insert pastes" "hello from clientX" "$(field)"

# 6. A middle click pastes a client's primary selection at the cursor.
printf ' primary' | wl-copy --primary --type text/plain
sleep 0.2
ctl motion 400 $Y
ctl button 2 click
sleep 0.3
check "middle click pastes the primary selection" "hello from clientX primary" "$(field)"
ctl capture "$ART/textfield-pasted.png"
