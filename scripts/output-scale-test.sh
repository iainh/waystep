#!/bin/sh
# Checks the OutputScales and OutputLayout defaults, scales set through
# output management, and the cursor theme and size clients see, headless.
#
# Usage: scripts/output-scale-test.sh
#
# Runs waystep three times, each with a fresh HOME and this script as the
# startup command. Prints one line per check and exits 1 if any failed.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
CTL=$ROOT/zig-out/bin/waystepctl

if [ "${1:-}" = --inner ]; then
	TMP=${SCALE_TMP:?}
	# Writes go to the session's temporary HOME, never the real one.
	wd() { HOME="$TMP" "$WM_WDWRITE" WindowMaker "$1" "$2"; }
	OUT=$TMP/out
	: >"$OUT"
	trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT
	check() { # check NAME EXPECTED ACTUAL
		if [ "$2" = "$3" ]; then
			echo "ok   $SCALE_CASE: $1" >>"$OUT"
		else
			printf 'FAIL %s: %s\n  expected: %s\n  actual:   %s\n' "$SCALE_CASE" "$1" "$2" "$3" >>"$OUT"
		fi
	}
	# Each output's name and scale, as "HEADLESS-1=1 HEADLESS-2=1.5".
	scales() { "$CTL" output | tr ';' '\n' | awk '{ printf "%s%s=%s", sep, $1, $4; sep = " " }'; }
	# wait_scales EXPECTED: up to 5 s for the defaults to be reloaded.
	wait_scales() {
		i=0
		while [ "$(scales)" != "$1" ] && [ $i -lt 50 ]; do
			sleep 0.1
			i=$((i + 1))
		done
	}
	check "XCURSOR_THEME" "$EXPECT_THEME" "${XCURSOR_THEME:-unset}"
	check "XCURSOR_SIZE" "$EXPECT_SIZE" "${XCURSOR_SIZE:-unset}"
	if [ "$SCALE_CASE" = scales ]; then
		# OutputScales at startup beats the command line's scale.
		check "startup" "HEADLESS-1=1 HEADLESS-2=1.5" "$(scales)"
		# Changing it rescales; an output that lost its entry goes back.
		wd OutputScales '{ "HEADLESS-1" = 2; }'
		wait_scales "HEADLESS-1=2 HEADLESS-2=1"
		check "reload" "HEADLESS-1=2 HEADLESS-2=1" "$(scales)"
		# Output management (wlr-randr, kanshi) still applies; wlproto
		# changes the first head it is told about, HEADLESS-2.
		check "output management" "succeeded" "$("$T/wlproto" outputs 0 0 1.25 | sed -n '/succeeded\|failed\|cancelled/p')"
		check "managed scale" "HEADLESS-1=2 HEADLESS-2=1.25" "$(scales)"
		# A reload that leaves OutputScales alone keeps that scale.
		wd OpaqueResize YES
		sleep 1
		check "unrelated reload" "HEADLESS-1=2 HEADLESS-2=1.25" "$(scales)"
		# "Auto" for a headless output is its command line scale; the
		# scale output management set on the other one stays.
		wd OutputScales '{ "HEADLESS-1" = Auto; }'
		wait_scales "HEADLESS-1=1 HEADLESS-2=1.25"
		check "auto" "HEADLESS-1=1 HEADLESS-2=1.25" "$(scales)"
	fi
	# Each output's name, position and logical size.
	layout() { "$CTL" output | tr ';' '\n' | awk '{ printf "%s%s %s %s", sep, $1, $2, $3; sep = "; " }'; }
	# wait_layout EXPECTED: up to 5 s for the outputs to settle.
	wait_layout() {
		i=0
		while [ "$(layout)" != "$1" ] && [ $i -lt 50 ]; do
			sleep 0.1
			i=$((i + 1))
		done
	}
	if [ "$SCALE_CASE" = layout ]; then
		# OutputLayout at startup places and scales both outputs.
		check "startup scales" "HEADLESS-1=2 HEADLESS-2=1" "$(scales)"
		check "startup layout" "HEADLESS-1 0,0 320x240; HEADLESS-2 0,240 800x600" "$(layout)"
		# Output management lists them on once they are lit.
		check "listed at startup" "HEADLESS-1 on,HEADLESS-2 on" "$("$T/wlproto" outputs | cut -d' ' -f1-2 | sort | paste -sd,)"
		# A maximized window on the upper output and a window on the lower.
		"$CTL" motion 100 100 >/dev/null
		"$T/wlsolid" -g 200x100 -t Upper >/dev/null 2>&1 &
		sleep 1.5
		"$CTL" wm action maximize >/dev/null
		"$CTL" motion 400 500 >/dev/null
		"$T/wlsolid" -g 300x200 -t Lower >/dev/null 2>&1 &
		sleep 1.5
		"$CTL" button 1 click >/dev/null
		set -- $("$CTL" wm geometry)
		wx=$1 wy=$2
		# A reload turns the upper one off: the screen starts at the top
		# left again, so the lower one moves up, and its window with it...
		wd OutputLayout '{ "HEADLESS-1" = { Enabled = NO; }; "HEADLESS-2" = { Position = "0,240"; }; }'
		wait_layout "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600"
		check "turned off" "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600" "$(layout)"
		set -- $("$CTL" wm geometry)
		check "window follows its output" "$wx,$((wy - 240))" "$1,$2"
		# The upper one's window is maximized on the lower one instead.
		"$T/wlproto" toplevels activate Upper >/dev/null
		sleep 0.3
		check "window moves off a display that is off" "0 0 798 568 3" "$("$CTL" wm geometry)"
		# ...and back on somewhere else, at its OutputScales scale.
		wd OutputLayout '{ "HEADLESS-1" = { Position = "800,240"; }; "HEADLESS-2" = { Position = "0,240"; }; }'
		wait_layout "HEADLESS-1 800,0 640x480; HEADLESS-2 0,0 800x600"
		check "turned on" "HEADLESS-1 800,0 640x480; HEADLESS-2 0,0 800x600" "$(layout)"
		# The upper one's window goes back to it, maximized there.
		sleep 0.3
		"$T/wlproto" toplevels activate Upper >/dev/null
		sleep 0.3
		check "window back on its display" "800 0 638 448 3" "$("$CTL" wm geometry)"
		# Output management still lists an output that is off, so that the
		# control centre can turn it on again.
		wd OutputLayout '{ "HEADLESS-1" = { Enabled = NO; }; }'
		wait_layout "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600"
		check "listed while off" "HEADLESS-1 off,HEADLESS-2 on" "$("$T/wlproto" outputs | cut -d' ' -f1-2 | sort | paste -sd,)"
		# wlproto moves the first head it is told about, HEADLESS-2, and
		# turns the others on where they are.
		check "turned on by output management" "succeeded" "$("$T/wlproto" outputs 800 0 | sed -n '/succeeded\|failed\|cancelled/p')"
		check "on again" "HEADLESS-1 0,0 640x480; HEADLESS-2 800,0 800x600" "$(layout)"
	fi
	if [ "$SCALE_CASE" = lid ]; then
		# HEADLESS-1 stands in for the laptop's panel.
		"$CTL" output HEADLESS-1 builtin >/dev/null
		start=$(layout)
		check "startup layout" "HEADLESS-1 0,0 640x480; HEADLESS-2 640,0 800x600" "$start"
		# Windows on the panel: one as it is, one maximized, and one the
		# user moves while the lid is closed.
		"$CTL" motion 100 100 >/dev/null
		"$T/wlsolid" -g 200x100 -t Panel >/dev/null 2>&1 &
		sleep 1.5
		pg=$("$CTL" wm geometry)
		"$CTL" motion 300 300 >/dev/null
		"$T/wlsolid" -g 200x100 -t PanelMax >/dev/null 2>&1 &
		sleep 1.5
		pre=$("$CTL" wm geometry)
		"$CTL" wm action maximize >/dev/null
		sleep 0.3
		pm=$("$CTL" wm geometry)
		"$CTL" motion 400 50 >/dev/null
		"$T/wlsolid" -g 150x80 -t Moved >/dev/null 2>&1 &
		sleep 1.5
		# A window on the external display.
		"$CTL" motion 900 100 >/dev/null
		"$T/wlsolid" -g 200x100 -t External >/dev/null 2>&1 &
		sleep 1.5
		set -- $("$CTL" wm geometry)
		wx=$1 wy=$2
		# Closing the lid turns the panel off; the external display moves
		# to the top left, and its window with it.
		"$CTL" output lid close >/dev/null
		wait_layout "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600"
		check "lid closed" "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600" "$(layout)"
		"$T/wlproto" toplevels activate External >/dev/null
		sleep 0.3
		set -- $("$CTL" wm geometry)
		check "window follows the external display" "$((wx - 640)),$wy" "$1,$2"
		# The panel's windows are on the external display now; the user
		# drags one by its titlebar.
		"$T/wlproto" toplevels activate Moved >/dev/null
		sleep 0.3
		set -- $("$CTL" wm geometry)
		bx=$1 by=$2
		"$CTL" motion $((bx + 60)) $((by + 8)) >/dev/null
		"$CTL" button 1 press >/dev/null
		for d in 5 10 15 20 25 30; do
			sleep 0.05
			"$CTL" motion $((bx + 60 + d)) $((by + 8 + d * 2 / 3)) >/dev/null
		done
		sleep 0.05
		"$CTL" button 1 release >/dev/null
		sleep 0.3
		set -- $("$CTL" wm geometry)
		mx=$1 my=$2
		check "user moved a window" "$((bx + 30)),$((by + 20))" "$mx,$my"
		# Opening it puts the panel back where it was.
		"$CTL" output lid open >/dev/null
		wait_layout "$start"
		check "lid opened" "$start" "$(layout)"
		sleep 0.3
		"$T/wlproto" toplevels activate External >/dev/null
		sleep 0.3
		set -- $("$CTL" wm geometry)
		check "window back beside the panel" "$wx,$wy" "$1,$2"
		# The panel's windows go back where they were, maximized again; the
		# one the user moved stays on the external display.
		"$T/wlproto" toplevels activate Panel >/dev/null
		sleep 0.3
		check "window back on the panel" "$pg" "$("$CTL" wm geometry)"
		"$T/wlproto" toplevels activate PanelMax >/dev/null
		sleep 0.3
		check "maximized window back on the panel" "$pm" "$("$CTL" wm geometry)"
		"$CTL" wm action maximize >/dev/null
		sleep 0.3
		check "unmaximized where it was on the panel" "$pre" "$("$CTL" wm geometry)"
		"$T/wlproto" toplevels activate Moved >/dev/null
		sleep 0.3
		set -- $("$CTL" wm geometry)
		check "moved window stays" "$((mx + 640)),$my" "$1,$2"
		# Unplugging the external display with the lid closed leaves the
		# panel on, and plugging one in turns it off again.
		"$CTL" output lid close >/dev/null
		wait_layout "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600"
		"$CTL" output HEADLESS-2 remove >/dev/null
		wait_layout "HEADLESS-1 0,0 640x480"
		check "panel on when alone" "HEADLESS-1 0,0 640x480" "$(layout)"
		"$CTL" output add 800x600 >/dev/null
		wait_layout "HEADLESS-1 0,0 0x0; HEADLESS-3 0,0 800x600"
		check "panel off when plugged in" "HEADLESS-1 0,0 0x0; HEADLESS-3 0,0 800x600" "$(layout)"
	fi
	if [ "$SCALE_CASE" = primary ]; then
		# The output listed as primary, and RandR's primary output in X.
		primary() { "$CTL" output | tr ';' '\n' | awk '$NF == "primary" { print $1 }'; }
		xprimary() {
			i=0
			while [ "$("$T/xprimary")" != "$1" ] && [ $i -lt 30 ]; do
				sleep 0.1
				i=$((i + 1))
			done
			"$T/xprimary"
		}
		# The Dock's x in the saved state.
		dock_x() {
			"$CTL" icons save >/dev/null
			# The Dock's own Position, not its icons', which sit deeper.
			sed -n '/^  Dock = {/,/^  };/s/^    Position = "\([-0-9]*\),.*/\1/p' "$WM_STATE/State"
		}
		check "startup layout" "HEADLESS-1 800,0 640x480; HEADLESS-2 0,0 800x600" "$(layout)"
		# Without Primary, the first output in the layout, HEADLESS-1, on
		# the right; KeepDockOnPrimaryHead puts the Dock on its right edge.
		check "default primary" "HEADLESS-1" "$(primary)"
		check "default X primary" "HEADLESS-1" "$(xprimary HEADLESS-1)"
		check "Dock on the default primary" "1376" "$(dock_x)"
		# Primary makes HEADLESS-2, on the left, the primary head.
		wd OutputLayout '{ "HEADLESS-1" = { Position = "800,0"; }; "HEADLESS-2" = { Position = "0,0"; Primary = YES; }; }'
		i=0
		while [ "$(primary)" != HEADLESS-2 ] && [ $i -lt 50 ]; do
			sleep 0.1
			i=$((i + 1))
		done
		check "chosen primary" "HEADLESS-2" "$(primary)"
		check "chosen X primary" "HEADLESS-2" "$(xprimary HEADLESS-2)"
		check "Dock on the chosen primary" "736" "$(dock_x)"
		# Turned off, it is not primary; the first output is.
		wd OutputLayout '{ "HEADLESS-1" = { Position = "800,0"; }; "HEADLESS-2" = { Enabled = NO; Primary = YES; }; }'
		wait_layout "HEADLESS-1 0,0 640x480; HEADLESS-2 0,0 0x0"
		check "primary off" "HEADLESS-1" "$(primary)"
		check "X primary off" "HEADLESS-1" "$(xprimary HEADLESS-1)"
	fi
	if [ "$SCALE_CASE" = offalone ]; then
		# OutputLayout turns the only display off: it stays on...
		check "only display stays on" "HEADLESS-1 0,0 640x480" "$(layout)"
		# ...until another one is on.
		"$CTL" output add 800x600 >/dev/null
		wait_layout "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600"
		check "off once another is on" "HEADLESS-1 0,0 0x0; HEADLESS-2 0,0 800x600" "$(layout)"
	fi
	exit 0
fi

[ -x "$ROOT/zig-out/bin/waystep" ] || { echo "missing zig-out/bin/waystep; run zig build" >&2; exit 2; }
[ -x "$T/wlproto" ] || { echo "missing tools/wlproto; run make -C tools" >&2; exit 2; }
TMP=$(mktemp -d "$ROOT/.amp/in/scale.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

failed=0
H=
# home CASE: a fresh HOME for CASE in $H.
home() {
	H=$TMP/$1
	mkdir -p "$H"
	ours_home "$H"
}
# wd KEY VALUE: writes a default into $H, never the real HOME.
wd() { HOME="${H:?}" "$WM_WDWRITE" WindowMaker "$1" "$2"; }
# run CASE EXPECT_THEME EXPECT_SIZE [ENV...]: one session in $H.
run() {
	c=$1 theme=$2 size=$3
	shift 3
	xw=--no-xwayland
	if [ "${WITH_XWAYLAND:-}" = 1 ]; then xw=; fi
	env -u DISPLAY -u XCURSOR_THEME -u XCURSOR_SIZE HOME="${H:?}" SCALE_TMP="$H" SCALE_CASE="$c" \
		EXPECT_THEME="$theme" EXPECT_SIZE="$size" "$@" timeout 60 "$ROOT/zig-out/bin/waystep" \
		--headless "${OUTPUTS:-640x480,800x600}" --system-fontconfig $xw -s "exec sh '$0' --inner" >"$H/waystep.log" 2>&1 || true
	if [ ! -f "$H/result" ]; then
		tail -n 20 "$H/waystep.log" >&2
		echo "FAIL $c: waystep stopped before the checks finished"
		failed=1
		return 0
	fi
	cat "$H/result"
	if grep -q '^FAIL' "$H/result"; then failed=1; fi
	return 0
}

# 1. Scales; the cursor comes from the environment.
home scales
wd OutputScales '{ "HEADLESS-2" = 1.5; }'
run scales FromEnv 32 XCURSOR_THEME=FromEnv XCURSOR_SIZE=32

# 2. The CursorTheme and CursorSize defaults beat the environment.
home defaults
wd CursorTheme FromDefaults
wd CursorSize 48
run defaults FromDefaults 48 XCURSOR_THEME=FromEnv XCURSOR_SIZE=32

# 3. With neither, the theme the default theme inherits, at 24 pixels.
home index
mkdir -p "$H/.icons/default"
printf '[Icon Theme]\nInherits=FromIndex\n' >"$H/.icons/default/index.theme"
run index FromIndex 24

# 4. OutputLayout: positions, scales and turning outputs off and on.
home layout
wd OutputLayout '{ "HEADLESS-1" = { Position = "0,0"; Scale = 2; }; "HEADLESS-2" = { Position = "0,240"; }; }'
run layout default 24

# 5. Closing a laptop's lid turns its panel off while another display is on.
home lid
run lid default 24

# 6. The primary display, for the Dock and for X programs.
home primary
wd KeepDockOnPrimaryHead YES
wd OutputLayout '{ "HEADLESS-1" = { Position = "800,0"; }; "HEADLESS-2" = { Position = "0,0"; }; }'
WITH_XWAYLAND=1
run primary default 24
WITH_XWAYLAND=

# 7. OutputLayout turning off the only display at startup.
home offalone
wd OutputLayout '{ "HEADLESS-1" = { Enabled = NO; }; }'
OUTPUTS=640x480 run offalone default 24

exit $failed
