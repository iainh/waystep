#!/bin/sh
# Exercises waystep's desktop protocols with tools/wlproto, headless.
#
# Usage: scripts/protocols-test.sh
#
# Runs waystep 640x480 with a fresh HOME and this script's checks as its
# startup command, so the clients inherit WAYLAND_DISPLAY and the control
# socket. Prints one line per check and exits 1 if any failed. Captures go
# to .amp/in/artifacts/proto-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl

if [ "${1:-}" != --inner ]; then
	[ -x "$ROOT/zig-out/bin/waystep" ] || { echo "missing zig-out/bin/waystep; run zig build" >&2; exit 2; }
	for t in wlproto wlsolid wlworkspaces pngdiff; do
		[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/proto.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	ours_home "$TMP/home"
	env -u DISPLAY HOME="$TMP/home" PROTO_TMP="$TMP" timeout 120 "$ROOT/zig-out/bin/waystep" --headless 640x480 \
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
TMP=${PROTO_TMP:?}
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
	"$CTL" capture "$ART/proto-$1.png" >/dev/null
}

# 1. A top panel takes 30 pixels; a new window is placed below it.
"$T/wlproto" panel top 30 cc3333 >"$TMP/panel" 2>&1 &
PANEL=$!
wait_for "$TMP/panel" ready
"$T/wlsolid" -g 200x100 -t A -a appA -c ffffff >/dev/null 2>&1 &
A=$!
sleep 0.5
"$T/wlsolid" -g 200x100 -t B -a appB -c ffffff >/dev/null 2>&1 &
B=$!
sleep 0.5
capture panel

# 2. Taskbars see both windows; B was mapped last and has the focus.
check "toplevels listed" "A|appA|
B|appB|activated" "$("$T/wlproto" toplevels | sort)"

# 3. Activating A focuses it; minimising hides it; unminimising restores it.
"$T/wlproto" toplevels activate A >/dev/null
check "activate" "A|appA|activated" "$("$T/wlproto" toplevels | grep '^A|')"
"$T/wlproto" toplevels minimize A >/dev/null
check "minimize" "A|appA|minimized" "$("$T/wlproto" toplevels | grep '^A|')"
capture minimized
"$T/wlproto" toplevels unminimize A >/dev/null
check "unminimize" "A|appA|activated" "$("$T/wlproto" toplevels | grep '^A|')"
"$T/wlproto" toplevels maximize A >/dev/null
check "maximize" "A|appA|maximized,activated" "$("$T/wlproto" toplevels | grep '^A|')"
capture maximized

# 4. Closing B through the taskbar ends its client.
"$T/wlproto" toplevels close B >/dev/null
sleep 0.3
if kill -0 "$B" 2>/dev/null; then check "close" "B exited" "B still running"; else check "close" "B exited" "B exited"; fi

# 5. Idle: no input for 500 ms idles; a key resumes; an inhibitor stops it.
"$T/wlproto" idle 500 >"$TMP/idle" 2>&1 &
IDLE=$!
wait_for "$TMP/idle" ready
sleep 1
"$CTL" key Shift_L >/dev/null
sleep 0.2
check "idle notify" "ready idled resumed" "$(tr '\n' ' ' <"$TMP/idle" | sed 's/ $//')"
kill "$IDLE"
"$T/wlproto" inhibit >"$TMP/inhibit" 2>&1 &
INHIBIT=$!
wait_for "$TMP/inhibit" ready
"$T/wlproto" idle 300 >"$TMP/idle2" 2>&1 &
IDLE=$!
sleep 1
check "idle inhibited" "ready" "$(tr '\n' ' ' <"$TMP/idle2" | sed 's/ $//')"
kill "$INHIBIT"
sleep 0.6
check "inhibitor gone" "ready idled" "$(tr '\n' ' ' <"$TMP/idle2" | sed 's/ $//')"
kill "$IDLE"

# 6. A virtual pointer moves the cursor and counts as activity.
"$T/wlproto" idle 300 >"$TMP/idle3" 2>&1 &
IDLE=$!
sleep 0.6
"$T/wlproto" pointer 5 5
sleep 0.2
check "virtual pointer" "ready idled resumed" "$(tr '\n' ' ' <"$TMP/idle3" | sed 's/ $//')"
kill "$IDLE"

# 7. The session lock covers everything until the client unlocks.
"$T/wlproto" lock 1500 33cc33 >"$TMP/lock" 2>&1 &
LOCK=$!
wait_for "$TMP/lock" ready
sleep 0.3
capture locked
wait "$LOCK" || true
check "lock and unlock" "locked ready unlocked" "$(tr '\n' ' ' <"$TMP/lock" | sed 's/ $//')"
sleep 0.2
capture unlocked

# 8. A lock client that dies leaves the session locked; a new one can
#    take over and unlock.
"$T/wlproto" lock 200 3333cc die >"$TMP/lock2" 2>&1 || true
sleep 0.3
capture lock-died
"$T/wlproto" lock 200 33cc33 >"$TMP/lock3" 2>&1 || true
check "relock after crash" "locked ready unlocked" "$(tr '\n' ' ' <"$TMP/lock3" | sed 's/ $//')"
sleep 0.2
capture relocked-unlocked

# 9. Output management moves the head.
OUTS=$("$T/wlproto" outputs 100 0 2>&1 || true); echo "$OUTS" >"$TMP/outs"; cp "$TMP/outs" "$ART/proto-outs.txt"
check "output move" "succeeded" "$(echo "$OUTS" | sed -n 2p)"
check "output moved" "+100+0" "$(echo "$OUTS" | sed -n 3p | sed 's/.*\(+[0-9]*+[0-9]*\)$/\1/')"
"$T/wlproto" outputs 0 0 >/dev/null 2>&1 || true

# 10. ext-workspace-v1: deactivating the current workspace goes back to
#     the last one used; assigning to the one group changes nothing; a
#     remove deletes from the last workspace down to it, and stops at one
#     with a window on it.
W=$T/wlworkspaces
"$W" create two create three create four activate three >/dev/null
check "ws deactivate" "0 Workspace 1|1 two|2 three [active]|3 four|" "$("$W" list | tr '\n' '|')"
"$W" activate two deactivate two >/dev/null
check "ws deactivated" "0 Workspace 1|1 two|2 three [active]|3 four|" "$("$W" list | tr '\n' '|')"
"$W" assign four >/dev/null
check "ws assign" "0 Workspace 1|1 two|2 three [active]|3 four|" "$("$W" list | tr '\n' '|')"
"$T/wlproto" toplevels activate A >/dev/null
"$CTL" workspace move 4 >/dev/null
"$W" remove two >/dev/null
check "ws remove in use" "0 Workspace 1|1 two|2 three [active]|3 four|" "$("$W" list | tr '\n' '|')"
capture ws-in-use
"$CTL" key Return >/dev/null
"$CTL" workspace move 1 >/dev/null
"$W" remove two >/dev/null
check "ws remove" "0 Workspace 1 [active]|" "$("$W" list | tr '\n' '|')"

kill "$PANEL" "$A" 2>/dev/null || true
sleep 0.3

# 11. A client that draws a margin around its window geometry, as GTK and
#     Firefox do for their shadows, looks and is placed like one without:
#     the frame wraps the geometry, and the margin is neither shown nor
#     clicked. A client that decorates itself gets no frame.
same() { # same A B [REGION]: whether two captures match
	if "$T/pngdiff" "$ART/proto-$1.png" "$ART/proto-$2.png" ${3:+--region "$3"} >/dev/null; then echo same; else echo differs; fi
}
click() {
	"$CTL" motion "$1" "$2" >/dev/null
	"$CTL" button 1 click >/dev/null
	sleep 0.3
}
"$T/wlsolid" -g 200x120 -t geometry -c ffffff >/dev/null 2>&1 &
P=$!
sleep 0.5
G=$("$CTL" wm geometry)
capture geometry-plain
kill "$P"
sleep 0.3
"$T/wlsolid" -g 200x120 -M 20 -t geometry -c ffffff -k >/dev/null 2>&1 &
P=$!
sleep 0.5
check "margin: placed by its geometry" "$G" "$("$CTL" wm geometry)"
capture geometry-margin
check "margin: frame wraps the geometry" same "$(same geometry-plain geometry-margin)"
set -- $G
# Just right of the frame, in the margin.
click $(($1 + 215)) $(($2 + 60))
capture geometry-margin-click
check "margin: not clicked" same "$(same geometry-plain geometry-margin-click)"
click $(($1 + 100)) $(($2 + 60))
capture geometry-inside-click
check "margin: inside clicked" differs "$(same geometry-plain geometry-inside-click)"
kill "$P"
sleep 0.3
"$T/wlsolid" -g 200x120 -M 20 -C -t csd -c ffffff -k >/dev/null 2>&1 &
P=$!
sleep 0.5
set -- $("$CTL" wm geometry)
check "csd: size" "200 120" "$3 $4"
capture csd
# Where a titlebar would be.
click $(($1 + 100)) $(($2 + 3))
capture csd-click
check "csd: no titlebar" differs "$(same csd csd-click "$1,$2,200,120")"
kill "$P"
sleep 0.3

# 12. A client's own minimize button (xdg_toplevel.set_minimized)
#     miniaturizes its window, which then has no focus.
"$T/wlsolid" -g 200x120 -C -t minimize -c ffffff -m >/dev/null 2>&1 &
P=$!
sleep 0.5
set -- $("$CTL" wm geometry)
click $(($1 + 100)) $(($2 + 60))
sleep 1
check "csd: minimize button" "error: no focused window" "$("$CTL" wm geometry)"
kill "$P"
