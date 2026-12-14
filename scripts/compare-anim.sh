#!/bin/sh
# Compares Window Maker's animations, frame by frame, with waystep's.
#
# Usage: scripts/compare-anim.sh [SCENARIO...]
#
# The reference runs with tools/animcap.so, which captures the root window
# from inside wmaker at every animation step (where it sleeps, or after it
# moves a window); waystep captures the same steps with `waystepctl anim
# capture DIR`. Every step of each side is compared with the step of the
# same number on the other, and the counts must agree.
#
# Scenarios (all by default):
#   zoom, twist, flip  miniaturize a window with IconificationStyle set,
#                     then double-click its miniwindow
#   none              the same with IconificationStyle = None: no steps
#   disabled          zoom with DisableAnimations = YES: no steps
#   shade, shade-slow  double-click the titlebar to shade, then to unshade
#                     (ShadeSpeed fast, slow)
#   hide              hide an application (-a) and unhide it from its icon
#   arrange           two miniwindows, the second moved, then the root
#                     menu's Arrange Icons through the keyboard
#   launch            double-click a docked application: its icon slides
#                     from the icon yard to the Dock
#   urgent            an X window sets the UrgencyHint: its icon bounces
#   bounce, bounce-raise, bounce-none
#                     a second application starts and its icon bounces
#                     in Window Maker (not in waystep, as its window
#                     opens in sight); with RaiseAppIconsWhenBouncing over
#                     a window that covers it, or not at all with
#                     DoNotMakeAppIconsBounce
#
# Writes .amp/in/artifacts/anim-NAME-NNNN-{ref,ours,diff}.png for frames
# that differ and prints each scenario's frame counts and differing frames.
# Exits 0 when every frame of every scenario matches, 1 otherwise, 2 on
# errors.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl
PREFIX=$ROOT/deps/wmaker-prefix
[ -x "$ROOT/zig-out/bin/waystep" ] && [ -x "$CTL" ] || { echo "missing zig-out/bin; run zig build" >&2; exit 2; }
for t in xsolid wlsolid xinput pngdiff animcap.so solidapp; do
	[ -e "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/cmpanim.XXXXXX")
trap '[ -n "${KEEP:-}" ] || rm -rf "${TMP:?}"' EXIT
# WayStep shows Window Maker's icons here, as the reference does.
"$ROOT/scripts/windowmaker-icons.sh" "$TMP/etc"
export WAYSTEP_PKGCONFDIR="$TMP/etc"
[ -z "${KEEP:-}" ] || echo "keeping $TMP" >&2

# seed NAME DEFAULTS...: a setup script that installs the global defaults
# and writes KEY VALUE pairs with wdwrite; prints its path.
seed() {
	f=$TMP/seed-$1
	shift
	{
		echo '#!/bin/sh'
		echo 'set -eu'
		echo 'mkdir -p "$WM_CONFIG" "$WM_STATE"'
		echo "cp '$PREFIX/etc/WindowMaker/WindowMaker' \"\$WM_CONFIG/\""
		while [ $# -ge 2 ]; do
			echo "\"\$WM_WDWRITE\" WindowMaker $1 '$2'"
			shift 2
		done
	} >"$f"
	chmod +x "$f"
	echo "$f"
}

# A WMState whose Dock holds a solidapp launcher at (0, 1).
DOCKSTATE=$TMP/dockstate
cat >"$DOCKSTATE" <<EOF
{
  Dock = {
    Applications = (
      {Command = "-"; Name = Logo.WMDock; AutoLaunch = No; Forced = No; Position = "0,0"; Lock = No;},
      {Command = "$T/solidapp -g 300x200 -t Untitled -c ffffff -a xsolid"; Name = xsolid.xsolid; AutoLaunch = No; Forced = No; Position = "0,1"; Lock = No;}
    );
    Position = "960,0";
    Lowered = Yes;
  };
}
EOF

# Steps, one per line, as in compare-input.sh: motion X Y, down N, up N,
# key K, keydown K, keyup K, sleep MS, plus
#   anim on [sleep|move|both]   start capturing animation steps
#   anim off                    stop
#   client ARGS                 another client (xsolid / wlsolid)
#   xclient ARGS                an X client on both sides (xsolid)
#   ref CMD / ours CMD          one side only
scenario() {
	CLIENT="-g 300x200 -t Untitled -c ffffff"
	XMODE=
	SETUP=$(seed base)
	s=$TMP/steps-$1
	case "$1" in
	zoom | twist | flip | none)
		style=$(echo "$1" | sed 's/^./\U&/')
		SETUP=$(seed "$1" IconificationStyle "$style")
		printf 'motion 370 266\nsleep 100\nanim on\ndown 1\nup 1\nsleep 1500\nmotion 30 740\nsleep 100\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\nanim off\n' >"$s"
		;;
	disabled)
		SETUP=$(seed disabled DisableAnimations YES)
		printf 'motion 370 266\nsleep 100\nanim on\ndown 1\nup 1\nsleep 1500\nmotion 30 740\nsleep 100\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\nanim off\n' >"$s"
		;;
	shade | shade-slow)
		[ "$1" = shade ] || SETUP=$(seed slow ShadeSpeed slow)
		printf 'motion 500 266\nsleep 100\nanim on\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\nanim off\n' >"$s"
		;;
	hide)
		# Mod1+H (HideKey), then a double-click on the application icon.
		CLIENT="$CLIENT -a xsolid"
		printf 'motion 500 400\nsleep 100\nanim on\nkeydown Alt_L\nkey h\nkeyup Alt_L\nsleep 1500\nmotion 32 736\nsleep 100\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\nanim off\n' >"$s"
		;;
	arrange)
		# AutoArrangeIcons: two windows miniaturized with Mod1+M, then the
		# first miniwindow deiconified; the other slides into its place.
		SETUP=$(seed arrange AutoArrangeIcons YES IconificationStyle None)
		printf 'client -g 200x150 -t Second -c 80c0ff\nmotion 900 600\nkeydown Alt_L\nkey m\nkeyup Alt_L\nsleep 500\nkeydown Alt_L\nkey m\nkeyup Alt_L\nsleep 500\nmotion 32 736\nsleep 100\nanim on\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\nanim off\n' >"$s"
		;;
	launch)
		# A docked application, not running, started from elsewhere: a
		# temporary icon slides from the icon yard to its Dock icon.
		SETUP=$(seed launch)
		cat "$DOCKSTATE" >"$TMP/dockstate-launch"
		printf "#!/bin/sh\nset -eu\n'%s'\ncp '%s' \"\$WM_STATE/WMState\"\n" "$(seed launch0)" "$DOCKSTATE" >"$SETUP"
		CLIENT="-g 200x150 -t Other -c 80c0ff"
		printf 'motion 500 700\nsleep 100\nanim on\nclient -g 300x200 -t Untitled -c ffffff -a xsolid\nsleep 1500\nanim off\n' >"$s"
		;;
	urgent)
		# An X application whose window sets the UrgencyHint once its
		# first bounce is over: it bounces again (both sides run xsolid,
		# waystep through XWayland).
		XMODE=-x
		CLIENT="$CLIENT -a xsolid -U 4000"
		printf 'motion 500 700\nsleep 1500\nanim on move\nsleep 3500\nanim off\n' >"$s"
		;;
	bounce | bounce-raise | bounce-none)
		# A second application starts: its new icon bounces up from the
		# icon yard (captured at every move). bounce-raise raises it
		# above the first window, which covers the yard; bounce-none sets
		# DoNotMakeAppIconsBounce.
		CLIENT="$CLIENT -a xsolid"
		case "$1" in
		bounce-raise)
			SETUP=$(seed raise RaiseAppIconsWhenBouncing YES)
			CLIENT="-g 1000x730 -t Untitled -c ffffff -a xsolid"
			;;
		bounce-none) SETUP=$(seed nobounce DoNotMakeAppIconsBounce YES) ;;
		esac
		printf 'motion 500 700\nsleep 100\nanim on move\nclient -g 200x150 -t Second -c 80c0ff -a appb\nsleep 1500\nanim off\n' >"$s"
		;;
	*)
		echo "unknown scenario: $1" >&2
		exit 2
		;;
	esac
}

# run NAME: runs both sides and compares.
run() {
	name=$1
	scenario "$name"
	d=$TMP/$name
	mkdir -p "$d/ref" "$d/ours" "$d/oursh"
	OURCLIENT=wlsolid
	XOPT=--no-xwayland
	if [ -n "$XMODE" ]; then
		OURCLIENT=xsolid
		XOPT=
	fi
	REF=$d/ref.sh
	OURS=$d/ours.sh
	{
		echo '#!/bin/sh'
		echo "X='$T'"
		echo "\$X/xsolid $CLIENT >/dev/null 2>&1 &"
		echo 'sleep 1'
	} >"$REF"
	{
		echo '#!/bin/sh'
		echo "C='$CTL'"
		echo "X='$T'"
		echo 'exec >/dev/null 2>&1'
		echo "\$X/$OURCLIENT $CLIENT &"
		echo 'sleep 1'
	} >"$OURS"
	while IFS= read -r line || [ -n "$line" ]; do
		set -- $line
		[ $# -gt 0 ] || continue
		cmd=$1
		shift
		case "$cmd" in
		motion)
			echo "\$X/xinput motion $1 $2" >>"$REF"
			echo "\$C motion $1 $2" >>"$OURS"
			;;
		down | up)
			echo "\$X/xinput $cmd $1" >>"$REF"
			a=press
			[ "$cmd" = up ] && a=release
			echo "\$C button $1 $a" >>"$OURS"
			;;
		key)
			echo "\$X/xinput key $1" >>"$REF"
			echo "\$C key $1" >>"$OURS"
			;;
		keydown | keyup)
			echo "\$X/xinput $cmd $1" >>"$REF"
			case "$1" in Control_L) m=ctrl ;; Alt_L) m=alt ;; Shift_L) m=shift ;; *) m= ;; esac
			if [ "$cmd" = keydown ]; then echo "\$C mods $m" >>"$OURS"; else echo "\$C mods none" >>"$OURS"; fi
			;;
		sleep)
			echo "\$X/xinput sleep $1" >>"$REF"
			echo "sleep $(awk -v ms="$1" 'BEGIN { printf "%.3f", ms / 1000 }')" >>"$OURS"
			;;
		anim)
			if [ "$1" = on ]; then
				echo "echo ${2:-sleep} >'$d/ref/on'" >>"$REF"
				echo "\$C anim capture '$d/ours' ${2:-sleep}" >>"$OURS"
			else
				echo "rm -f '$d/ref/on'" >>"$REF"
				echo "\$C anim capture off" >>"$OURS"
			fi
			;;
		client)
			echo "\$X/xsolid $* >/dev/null 2>&1 & sleep 1" >>"$REF"
			echo "\$X/$OURCLIENT $* & sleep 1" >>"$OURS"
			;;
		ref) echo "$*" >>"$REF" ;;
		ours) echo "\$C $*" >>"$OURS" ;;
		*) echo "bad step: $line" >&2; exit 2 ;;
		esac
	done <"$TMP/steps-$name"
	echo 'sleep 0.2; $C quit' >>"$OURS"
	chmod +x "$REF" "$OURS"

	REF_HOME_SETUP=$SETUP REF_PRELOAD=$T/animcap.so ANIMCAP_DIR=$d/ref \
		"$ROOT/scripts/ref-capture.sh" "$d/ref-final.png" 1024 768 "$REF" >/dev/null
	ours_home "$d/oursh"
	HOME=$d/oursh "$SETUP"
	env -u DISPLAY HOME="$d/oursh" timeout 120 "$ROOT/zig-out/bin/waystep" --headless 1024x768 --system-fontconfig \
		$XOPT -s "exec '$OURS'" >"$d/waystep.log" 2>&1 || { tail -n 20 "$d/waystep.log" >&2; echo "$name: error"; return 2; }

	nr=$(ls "$d/ref" | grep -c '\.png$' || true)
	no=$(ls "$d/ours" | grep -c '\.png$' || true)
	bad=0
	for f in "$d"/ref/*.png; do
		[ -f "$f" ] || break
		b=$(basename "$f" .png)
		o=$d/ours/$b.png
		if [ ! -f "$o" ]; then
			bad=$((bad + 1))
			continue
		fi
		if ! "$T/pngdiff" "$f" "$o" "$d/diff.png" >"$d/diff.txt" 2>&1; then
			bad=$((bad + 1))
			cp "$f" "$ART/anim-$name-$b-ref.png"
			cp "$o" "$ART/anim-$name-$b-ours.png"
			cp "$d/diff.png" "$ART/anim-$name-$b-diff.png" 2>/dev/null || true
			echo "  $b: $(tail -n 1 "$d/diff.txt")"
		fi
	done
	note=
	if [ "$nr" -ne "$no" ] || [ $bad -ne 0 ]; then
		case " $INTENDED " in
		*" $name "*) note=" (intended: the new window fades in as it opens)" ;;
		esac
		case " $NO_BOUNCE " in
		*" $name "*) note=" (intended: the icon of a window that opens in sight does not bounce)" ;;
		esac
	fi
	echo "$name: $nr reference frames, $no ours, $bad differing$note"
	[ -n "$note" ] || { [ "$nr" -eq "$no" ] && [ $bad -eq 0 ]; }
}

# Scenarios in which a window opens while the animation is captured:
# WayStep fades it in, which Window Maker does not, so they report their
# differing frames but do not fail.
INTENDED="launch"
# Scenarios whose new window opens in sight: its application icon does
# not bounce, which Window Maker's does.
NO_BOUNCE="bounce bounce-raise"

[ $# -gt 0 ] || set -- zoom twist flip none disabled shade shade-slow hide arrange launch \
	bounce bounce-raise bounce-none urgent
status=0
for n in "$@"; do
	r=0
	run "$n" || r=$?
	[ $r -eq 0 ] || { [ $status -eq 2 ] || status=$r; }
done
exit $status
