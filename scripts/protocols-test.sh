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
	if [ ! -f "$TMP/finished" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "FAIL the checks stopped early (did waystep crash?)"
		exit 1
	fi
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

# The headless backend can accept a single fullscreen buffer without a
# DMA-BUF device. Capturing forces a rendered frame, so query it directly.
echo fullscreen | "$T/wlsolid" -U -a scanout-test >/dev/null 2>&1 &
FULL=$!
i=0
until "$CTL" presentation HEADLESS-1 | grep -q 'path=direct '; do
	i=$((i + 1))
	[ "$i" -lt 50 ] || break
	sleep 0.1
done
check "fullscreen buffer scans out without DMA-BUF" "path=direct feedback=unavailable fullscreen=wayland:scanout-test" \
	"$("$CTL" presentation HEADLESS-1 | tr ' ' '\n' | grep -E '^(path|feedback|fullscreen)=' | paste -sd ' ' -)"
kill "$FULL"
wait "$FULL" 2>/dev/null || true

# The browser unlock prompt asks for server decorations but supplies its
# own chrome. Its entire frame should be the client, centred on 640x480.
"$T/wlsolid" -a com.onepassword.OnePassword -t 1Password -g 400x370 -F 400x370 >/dev/null 2>&1 &
AUTH=$!
sleep 0.5
"$CTL" overview open >/dev/null
check "1Password unlock prompt is frameless and centred" "120 55 400 370" "$("$CTL" overview | cut -d' ' -f1-4)"
"$CTL" overview close >/dev/null
kill "$AUTH"
wait "$AUTH" 2>/dev/null || true
sleep 0.3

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
check "panel and windows require composition" yes "$("$CTL" presentation 0 | grep -q 'path=composited reason=multiple ' && echo yes)"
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

# 9. Output management moves the head, but a lone head goes back to the
#    screen's top left, where Window Maker's code expects the screen to
#    start.
OUTS=$("$T/wlproto" outputs 100 0 2>&1 || true); echo "$OUTS" >"$TMP/outs"; cp "$TMP/outs" "$ART/proto-outs.txt"
check "output move" "succeeded" "$(echo "$OUTS" | sed -n 2p)"
check "output moved back" "+0+0" "$(echo "$OUTS" | sed -n 3p | sed 's/.*\(+[0-9]*+[0-9]*\)$/\1/')"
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

# 13. Output power management turns the display off; input leaves it off
#     until the program turns it back on.
check "power off" "off" "$("$T/wlproto" power off)"
check "power off: output" " off" "$("$CTL" output | grep -o ' off')"
"$CTL" key Shift_L >/dev/null
sleep 0.2
check "power off: input leaves it off" " off" "$("$CTL" output | grep -o ' off')"
check "power on" "on" "$("$T/wlproto" power on)"
check "power on: output" "" "$("$CTL" output | grep -o ' off' || true)"

# 14. Gamma control: a headless output has no gamma ramps, so the control
#     fails, and WayStep carries on.
check "gamma: none headless" "failed" "$("$T/wlproto" gamma)"
check "gamma: still running" "ok: not bound" "$("$CTL" key Shift_L)"

# 15. A window that inhibits shortcuts gets the bound keys while it has
#     the focus, and only then.
state() { # state TITLE: the window's taskbar states
	"$T/wlproto" toplevels | grep "^$1|" | cut -d'|' -f3
}
"$T/wlsolid" -g 200x120 -t inhibit -S >"$TMP/shortcuts" 2>&1 &
P=$!
wait_for "$TMP/shortcuts" "shortcuts active"
check "shortcuts inhibited" "ok: the focused window inhibits key bindings" "$("$CTL" key F11)"
"$T/wlsolid" -g 200x120 -t other >/dev/null 2>&1 &
Q=$!
wait_for "$TMP/shortcuts" "shortcuts inactive"
check "shortcuts back with another window" "ok" "$("$CTL" key F11)"
"$CTL" key Escape >/dev/null
"$T/wlproto" toplevels activate inhibit >/dev/null
sleep 0.2
check "shortcuts inhibited again" "ok: the focused window inhibits key bindings" "$("$CTL" key F11)"
kill "$P" "$Q"
sleep 0.3

# 16. Focusing a window with a modal dialog (xdg-dialog-v1) focuses the
#     dialog; a transient that is not modal leaves the focus alone.
"$T/wlsolid" -g 300x200 -t owner -T 120x80 >/dev/null 2>&1 &
P=$!
sleep 0.6
"$T/wlproto" toplevels activate owner >/dev/null
check "transient: owner focused" "activated|" "$(state owner)|$(state Transient)"
kill "$P"
sleep 0.3
"$T/wlsolid" -g 300x200 -t owner -T 120x80 -D >/dev/null 2>&1 &
P=$!
sleep 0.6
"$T/wlproto" toplevels activate owner >/dev/null
check "modal dialog: takes the owner's focus" "|activated" "$(state owner)|$(state Transient)"
kill "$P"
sleep 0.3

# 17. xdg-foreign: another program's window becomes a child of the
#     exported one, as a portal's file chooser does, and as a modal
#     dialog takes its focus.
"$T/wlsolid" -g 300x200 -t exporter -E >"$TMP/export" 2>&1 &
P=$!
wait_for "$TMP/export" handle
H=$(sed -n 's/^handle //p' "$TMP/export")
"$T/wlsolid" -g 120x80 -t imported -P "$H" -D >"$TMP/import" 2>&1 &
Q=$!
sleep 0.6
"$T/wlproto" toplevels activate exporter >/dev/null
check "foreign: child dialog takes the focus" "|activated" "$(state exporter)|$(state imported)"
kill "$P"
wait_for "$TMP/import" "import destroyed"
check "foreign: export gone" "import destroyed" "$(cat "$TMP/import")"
kill "$Q"

# 18. A panel's popup, which has no xdg parent until the panel claims it
#     (waybar's tooltips and tray menus), shows below the panel.
"$T/wlproto" popup 3333cc >"$TMP/popup" 2>&1 &
P=$!
wait_for "$TMP/popup" shown
sleep 0.3
capture popup
kill "$P"
sleep 0.3
capture popup-gone
check "panel popup" "shown differs" "$(cat "$TMP/popup") $(same popup popup-gone "10,30,100,60")"

# 19. waystep-dock-v1: a dock item takes a free Dock slot instead of a
#     window, grows by the free slots below it, moves with the modifier
#     held or by xdg_toplevel.move, and the Dock remembers its slot by
#     app_id. Destroying the item makes the toplevel a window.
dock_item() { # dock_item NAME APP_ID RRGGBB [move]: reads NAME.in; sets P
	rm -f "$TMP/$1.in"
	mkfifo "$TMP/$1.in"
	"$T/wlproto" dock "$2" "$3" ${4:-} <"$TMP/$1.in" >"$TMP/$1" 2>&1 &
	P=$!
}
last() { tail -n 1 "$TMP/$1"; }
slot() { # slot APP_ID: its Dock position in State
	"$CTL" icons save >/dev/null
	grep -A12 "Name = \"\\?$1\.$1\"\\?;" "$WM_STATE/State" | sed -n 's/.*Position = "\(.*\)";/\1/p' | head -n 1
}
drag() { # drag X Y1 Y2: Dock icon from (X, Y1) to Y2, pressed with the modifier
	"$CTL" motion "$1" "$2" >/dev/null
	"$CTL" mods alt >/dev/null
	"$CTL" button 1 press >/dev/null
	"$CTL" mods none >/dev/null
	for y in $(($2 + 10)) $((($2 + $3) / 2)) "$3"; do "$CTL" motion "$1" "$y" >/dev/null; done
	"$CTL" button 1 release >/dev/null
	sleep 0.5
}
dock_item A docka 3366cc
A=$P
exec 7>"$TMP/A.in"
wait_for "$TMP/A" ready
check "dock: one tile" "tile_size 64|orientation 0|configure 64x64|ready" "$(tr '\n' '|' <"$TMP/A" | sed 's/|$//')"
check "dock: first free slot" "0,1" "$(slot docka)"
check "dock: not a window" "" "$("$T/wlproto" toplevels)"
echo "tiles 2" >&7
wait_for "$TMP/A" 64x128
capture dock-two
# B takes the next free slot, 3, so A cannot have a third tile.
dock_item B dockb cc6633
B=$P
exec 8>"$TMP/B.in"
wait_for "$TMP/B" ready
check "dock: next free slot" "0,3" "$(slot dockb)"
echo "tiles 3" >&7
sleep 0.3
check "dock: fewer tiles granted" "configure 64x128" "$(last A)"
drag 608 96 352
check "dock: moved with the modifier" "0,5" "$(slot docka)"
capture dock-moved
# Started again, A goes back to its slot; a press it turns into
# xdg_toplevel.move takes it up to slot 1.
exec 7>&-
kill "$A"
sleep 0.3
check "dock: slot kept" "0,5" "$(slot docka)"
dock_item A docka 3366cc move
A=$P
exec 7>"$TMP/A.in"
wait_for "$TMP/A" ready
check "dock: back in its slot" "0,5" "$(slot docka)"
"$CTL" motion 608 352 >/dev/null
"$CTL" button 1 press >/dev/null
wait_for "$TMP/A" move
for y in 300 200 96; do "$CTL" motion 600 $y >/dev/null; done
"$CTL" button 1 release >/dev/null
sleep 0.5
check "dock: xdg_toplevel.move" "0,1" "$(slot docka)"
capture dock-client-move
# A menu opened from a dock item at the screen's right edge flips to the
# left, onto the screen. While it grabs it has the keyboard, which the
# focused window gets back once Escape closes it; clicking the item does
# not take the focus.
"$T/wlsolid" -g 200x120 -t focused -S >"$TMP/focused" 2>&1 &
F=$!
wait_for "$TMP/focused" "shortcuts active"
dock_item M dockm ffffff menu
M=$P
exec 9>"$TMP/M.in"
wait_for "$TMP/M" ready
check "dock menu: next free slot" "0,2" "$(slot dockm)"
"$CTL" motion 620 150 >/dev/null
"$CTL" button 3 click >/dev/null
wait_for "$TMP/M" "^menu"
sleep 0.3
capture dock-menu
check "dock menu: flipped onto the screen" "menu -55 22" "$(grep '^menu' "$TMP/M")"
check "dock menu: has the keyboard" "shortcuts inactive" "$(tail -n 1 "$TMP/focused")"
"$CTL" key Escape >/dev/null
wait_for "$TMP/M" closed
check "dock menu: Escape reaches it" "key 1|closed" "$(grep -E '^(key|closed)' "$TMP/M" | tr '\n' '|' | sed 's/|$//')"
sleep 0.3
capture dock-menu-closed
check "dock menu: keyboard back to the window" "shortcuts active" "$(tail -n 1 "$TMP/focused")"
check "dock menu: window keeps the focus" "activated" "$(state focused)"
exec 9>&-
kill "$M" "$F"
sleep 0.3
echo undock >&7
sleep 0.5
check "dock: undocked is a window" "Untitled|docka|activated" "$("$T/wlproto" toplevels)"
exec 7>&- 8>&-
kill "$A" "$B"
sleep 0.5
# An icon a dock item sets goes with the item: waystep keeps none of its
# buffers mapped once the client is gone.
mapped() { grep -c 'memfd:wlproto' "/proc/$PPID/maps" || true; }
BEFORE=$(mapped)
dock_item I docki 3366cc
I=$P
exec 9>"$TMP/I.in"
wait_for "$TMP/I" ready
echo "icon 256" >&9
sleep 0.3
exec 9>&-
kill "$I"
sleep 0.5
check "dock: a gone item's icon let go" "$BEFORE" "$(mapped)"

# 20. An overlay that takes the keyboard exclusively, as an
#     authentication prompt does, keeps it when no window has the focus,
#     and gets it past an open menu or panel. The focused window has it
#     back once the overlay goes.
prompt() { # prompt NAME: shows one; sets P
	"$T/wlproto" prompt 200 100 cccc33 >"$TMP/$1" 2>&1 &
	P=$!
	sleep 0.5
}
typed() { # typed NAME KEYSYM: what the prompt was told, after a key press
	"$CTL" key "$2" >/dev/null
	sleep 0.2
	tr '\n' '|' <"$TMP/$1" | sed 's/|$//'
}
"$T/wlsolid" -g 300x200 -t under -S >"$TMP/under" 2>&1 &
F=$!
wait_for "$TMP/under" "shortcuts active"
prompt over
check "prompt: takes the keyboard" "enter|key 30" "$(typed over a)"
capture prompt
"$CTL" workspace new >/dev/null
"$CTL" workspace switch 2 >/dev/null
check "prompt: keeps it on an empty workspace" "enter|key 30|key 48" "$(typed over b)"
"$CTL" workspace switch 1 >/dev/null
kill "$P"
sleep 0.3
check "prompt: keyboard back to the window" "shortcuts active" "$(tail -n 1 "$TMP/under")"
prompt last
kill "$F"
sleep 0.3
check "prompt: keeps it when the last window closes" "enter|key 30" "$(typed last a)"
kill "$P"
sleep 0.3
"$CTL" dialog run >/dev/null
prompt panel-over
check "prompt: gets the keys past a panel" "enter|key 30" "$(typed panel-over a)"
kill "$P"
"$CTL" dialog close >/dev/null
"$CTL" key F12 >/dev/null
prompt menu-over
check "prompt: gets the keys past the root menu" "enter|key 1" "$(typed menu-over Escape)"
kill "$P"
sleep 0.3
"$CTL" key Escape >/dev/null
dock_item M dockm ffffff menu
M=$P
exec 9>"$TMP/M.in"
wait_for "$TMP/M" ready
"$CTL" motion 620 150 >/dev/null
"$CTL" button 3 click >/dev/null
wait_for "$TMP/M" "^menu"
prompt grab-over
check "prompt: closes a program's menu" "closed" "$(last M)"
check "prompt: gets the keys past a program's menu" "enter|key 30" "$(typed grab-over a)"
kill "$P"
exec 9>&-
kill "$M"
sleep 0.3
# The overview, the pager and a keyboard move take every key, and the
# first two are above overlays: none may come between the prompt and what
# is typed, whichever came first.
"$T/wlsolid" -g 300x200 -t under >/dev/null 2>&1 &
F=$!
sleep 0.5
"$CTL" workspace set pager on >/dev/null
"$CTL" workspace pager >/dev/null
sleep 1
prompt pager-over
check "prompt: closes the pager" "enter|key 30" "$(typed pager-over a)"
capture prompt-pager
"$CTL" workspace pager >/dev/null
sleep 1
check "prompt: the pager stays closed" "enter|key 30|key 48" "$(typed pager-over b)"
kill "$P"
sleep 0.3
"$CTL" overview open >/dev/null
sleep 0.5
prompt overview-over
check "prompt: closes the overview" "closed" "$("$CTL" overview)"
"$CTL" overview open >/dev/null
check "prompt: the overview stays closed" "closed" "$("$CTL" overview)"
check "prompt: gets the keys past the overview" "enter|key 30" "$(typed overview-over a)"
kill "$P"
sleep 0.3
"$CTL" wm action move_resize >/dev/null
prompt move-over
check "prompt: gets the keys past a keyboard move" "enter|key 30" "$(typed move-over a)"
kill "$P"
sleep 0.3
"$CTL" key Escape >/dev/null
kill "$F"
: >"$TMP/finished"
