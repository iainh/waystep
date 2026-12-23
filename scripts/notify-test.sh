#!/bin/sh
# Clicks on notifications, headless, and checks what each click does.
#
# Usage: scripts/notify-test.sh
#
# Runs waystep 800x600 with a fresh HOME under its own session bus, so
# that it owns org.freedesktop.Notifications, and this script's checks as
# its startup command. The same bus stands in for the system bus, where
# logind, UPower and power-profiles-daemon never answer. Each check sends one notification with notify-send
# -A, which prints the key of the action run and exits once the
# notification closes, clicks it with tools/wlproto, and compares what
# notify-send printed. Prints one line per check and exits 1 if any
# failed. A capture of a notification goes to
# .amp/in/artifacts/notify-shown.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl

if [ "${1:-}" != --inner ]; then
	[ -x "$ROOT/zig-out/bin/waystep" ] || { echo "missing zig-out/bin/waystep; run zig build" >&2; exit 2; }
	[ -x "$T/wlproto" ] || { echo "missing tools/wlproto; run make -C tools" >&2; exit 2; }
	for t in notify-send dbus-run-session; do
		command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/notify.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	ours_home "$TMP/home"
	# Their names belong to services that never start, so a call to them
	# waits until it times out. The bus finds the service files through
	# XDG_DATA_HOME, not HOME.
	SERVICES=$TMP/home/.local/share/dbus-1/services
	mkdir -p "$SERVICES"
	for n in org.freedesktop.login1 org.freedesktop.UPower org.freedesktop.UPower.PowerProfiles; do
		printf '[D-BUS Service]\nName=%s\nExec=/bin/sleep 60\n' "$n" >"$SERVICES/$n.service"
	done
	# With a lock command to run, WayStep asks logind for a sleep
	# inhibitor until it has one.
	HOME="$TMP/home" "$WM_WDWRITE" Settings LockOnSuspend YES
	HOME="$TMP/home" "$WM_WDWRITE" Settings LockCommand true
	date +%s%N >"$TMP/launched"
	env -u DISPLAY -u DBUS_SESSION_BUS_ADDRESS HOME="$TMP/home" XDG_DATA_HOME="$TMP/home/.local/share" \
		NOTIFY_TMP="$TMP" timeout 60 dbus-run-session -- sh -c 'DBUS_SYSTEM_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS exec "$@"' sh \
		"$ROOT/zig-out/bin/waystep" --headless 800x600 \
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
TMP=${NOTIFY_TMP:?}
START_MS=$((($(date +%s%N) - $(cat "$TMP/launched")) / 1000000))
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

# Nothing at the start waits for logind or UPower, which do not answer.
check "start, logind and UPower silent: under 2 s" "yes" "$([ $START_MS -lt 2000 ] && echo yes || echo "no, $START_MS ms")"

# The only notification sits in the top right corner of the 800x600
# head, 340 pixels wide from x 388, its top at y 8: its title bar is the
# row from y 9 with the close box at its right end, its body starts
# below y 30, and its one button spans y 76 to 100.
CLOSE_X=719
CLOSE_Y=16
BODY_X=560
BODY_Y=50

# click NAME X Y [BUTTON]: sends a notification with a default action and
# a Reply button, clicks at X Y, and prints what notify-send printed, or
# "open" if the notification is still up a second later.
click() {
	notify-send -a Test -A default=Open -A reply=Reply "Iain Heggie" "Lunch tomorrow?" >"$TMP/$1" 2>&1 &
	NS=$!
	sleep 0.8
	[ "$1" != body ] || "$CTL" capture "$ART/notify-shown.png" >/dev/null
	"$T/wlproto" click "$2" "$3" ${4:-}
	i=0
	while kill -0 "$NS" 2>/dev/null; do
		i=$((i + 1))
		if [ $i -ge 10 ]; then
			kill "$NS"
			echo open
			return
		fi
		sleep 0.1
	done
	tr '\n' ' ' <"$TMP/$1" | sed 's/ $//'
}

sleep 1

# 1. The close box dismisses it without running the default action.
check "close box dismisses only" "" "$(click close "$CLOSE_X" "$CLOSE_Y")"
# 2. A left click on the body runs the default action.
check "body runs default action" "default" "$(click body "$BODY_X" "$BODY_Y")"
# 3. A right click on the body dismisses it without an action.
check "right click dismisses only" "" "$(click right "$BODY_X" "$BODY_Y" right)"
# 4. A click on the Reply button, under the text, runs its action.
check "button runs its action" "reply" "$(click button 560 88)"
# 5. A click outside it leaves it up.
check "click outside leaves it" "open" "$(click outside 100 300)"

# 6. A body of one 100 KB word is shown without holding up everything
# else while it is wrapped.
notify-send -a Test "Long" "$(head -c 100000 /dev/zero | tr '\0' x)" >/dev/null 2>&1 &
sleep 0.5
check "long body: still answering" "ok" "$(timeout 2 "$CTL" mods none 2>/dev/null || echo stalled)"
# 7. An image path naming a FIFO is not read: opening it would wait for
# a writer that never comes.
mkfifo "$TMP/fifo"
notify-send -a Test -h "string:image-path:$TMP/fifo" "Fifo" "body" >/dev/null 2>&1 &
sleep 0.5
check "fifo image: still answering" "ok" "$(timeout 2 "$CTL" mods none 2>/dev/null || echo stalled)"
# Open the FIFO for writing so a compositor stuck reading it can go on.
timeout 1 sh -c ": >'$TMP/fifo'" 2>/dev/null || true

# 8. Critical notifications, which never expire, are not kept without
# end: once many more have come, the first one is gone, and asking to
# replace it makes a new one.
FIRST=$(notify-send -p -u critical -a Test "Critical 0" "body")
i=1
while [ $i -le 40 ]; do
	notify-send -u critical -a Test "Critical $i" "body"
	i=$((i + 1))
done
AGAIN=$(notify-send -p -u critical -r "$FIRST" -a Test "Critical again" "body")
check "critical ones: oldest dropped" "dropped" "$([ "$AGAIN" != "$FIRST" ] && echo dropped || echo kept)"

# 9. A settings change asks logind for the sleep inhibitor again; with
# logind not answering, the compositor goes on meanwhile.
"$WM_WDWRITE" Settings ScreenDimDelay 45
sleep 0.2
check "settings change, logind silent: still answering" "ok" "$(timeout 0.5 "$CTL" mods none 2>/dev/null || echo stalled)"

# 10. Thousands of actions are cut to the buttons that fit, rather than
# walked again for each button every time the notification is drawn.
ACTIONS=$(seq 1 50000 | sed 's/.*/-A &=L/')
# shellcheck disable=SC2086
notify-send -a Test $ACTIONS "Many" "body" >/dev/null 2>&1 &
# Sending that many takes notify-send a while: ask throughout.
answer=ok
k=0
while [ $k -lt 24 ]; do
	timeout 2 "$CTL" mods none >/dev/null 2>&1 || answer=stalled
	sleep 0.25
	k=$((k + 1))
done
check "many actions: still answering" "ok" "$answer"

touch "$TMP/finished"
