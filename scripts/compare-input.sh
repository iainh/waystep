#!/bin/sh
# Compares real Window Maker with waystep after scripted pointer and key
# input, such as a window drag captured while the button is still held.
#
# Usage: scripts/compare-input.sh [-x] NAME WxH 'CLIENT-ARGS' STEPS
#
# Both sides start one solid-colour client (tools/xsolid or tools/wlsolid
# with CLIENT-ARGS; with -x, xsolid through waystep's XWayland on both
# sides), wait a second, run the steps from the file STEPS (or
# standard input for -), and capture the screen. Steps, one per line, with
# '#' starting a comment:
#
#   motion X Y          move the pointer
#   down N | up N       press or release button N
#   key K               press and release the key with keysym K
#   keydown K | keyup K hold or release K (Shift_L, Control_L, Alt_L and
#                       Super_L are modifiers on waystep's side)
#   sleep MS            wait
#   client 'ARGS'       start another solid-colour client and wait 1 s
#   ref CMD...          a shell command for the reference only ($XINPUT
#                       is tools/xinput, $HOME the session's home)
#   ours CMD...         a waystepctl command for waystep only
#   shell CMD...        a shell command for both sides
#   defaults KEY VALUE  set KEY in the user WindowMaker domain before the
#                       window manager starts (on top of the global
#                       domain); in VALUE, @SOLID@ is each side's client and
#                       @DATA@ the scripts/testdata directory
#   cursor              record the pointer's cursor; both sides' records
#                       must match (the reference uses the Adwaita theme
#                       so its cursors have names)
#
# The reference wmaker runs with tools/nograb.so preloaded, so the
# captures are not blocked while it grabs the server to draw outlines.
# Writes .amp/in/artifacts/cmp-NAME-{ref,ours,diff}.png and exits with
# pngdiff's status: 0 identical, 1 different, 2 error.
#
# Environment:
#   REGION    X,Y,W,H to compare only part of the screen
#   MASK      space-separated X,Y,W,H rectangles left out of the
#             comparison, such as text that names WayStep where Window
#             Maker names itself
#   KEEP_LOG  copy waystep's log to .amp/in/artifacts/cmp-NAME-ours.log
#   HOME_SETUP  executable run with HOME set to each side's fresh home
#             before the window manager starts (to write the defaults into
#             $WM_CONFIG, $WM_STATE and $WM_CACHE, see scripts/homes.sh)
#   KEEP_HOMES  directory to copy the homes into once both sessions ended,
#             as KEEP_HOMES/ref and KEEP_HOMES/ours
#   HEADS     outputs left to right as WxH,WxH (waystep's --headless);
#             the reference gets them as Xinerama heads on one screen
#             through tools/fakexinerama.so, and the dead space beside
#             shorter heads is left out of the comparison. WxH must then
#             be the heads' bounding size.
#   XCLIENT   the X client both sides start with -x (and the reference
#             without it) instead of xsolid, such as xdockapp; "none"
#             starts no client
#
# scripts/scenarios/*.txt run at 640x480 with the default client. The
# subdirectories need other settings:
#   heads/      -x, HEADS=1024x768,800x600 XCLIENT=none, size 1824x768
#   transient/  XCLIENT=none, size 1024x768, with and without -x
set -eu

# Our client, how long it gets to map, and whether waystep starts XWayland.
XCLIENT=${XCLIENT:-xsolid}
OURCLIENT=wlsolid
SETTLE=1
XOPT=--no-xwayland
if [ "${1:-}" = -x ]; then
	OURCLIENT=$XCLIENT
	SETTLE=2
	XOPT=
	shift
fi
[ $# -eq 4 ] || { echo "usage: $0 [-x] NAME WxH 'CLIENT-ARGS' STEPS|-" >&2; exit 2; }
NAME=$1
SIZE=$2
CLIENT=$3
STEPS=$4
case "$NAME" in *[!A-Za-z0-9._-]*|'') echo "bad name: $NAME" >&2; exit 2 ;; esac
W=${SIZE%x*}
H=${SIZE#*x}
case "$W$H" in *[!0-9]*|'') echo "bad size: $SIZE" >&2; exit 2 ;; esac

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl
[ -x "$ROOT/zig-out/bin/waystep" ] && [ -x "$CTL" ] || { echo "missing zig-out/bin; run zig build" >&2; exit 2; }
for t in xsolid wlsolid xinput pngdiff nograb.so; do
	[ -e "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/cmpinput.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
# WayStep shows Window Maker's icons here, as the reference does.
"$ROOT/scripts/windowmaker-icons.sh" "$TMP/etc"
export WAYSTEP_PKGCONFDIR="$TMP/etc"

if [ "$STEPS" = - ]; then
	cat >"$TMP/steps"
else
	cp "$STEPS" "$TMP/steps"
fi

# Both scripts get the steps translated line by line.
REF=$TMP/ref.sh
OURS=$TMP/ours.sh
{
	echo '#!/bin/sh'
	echo 'set -eu'
	echo "XINPUT='$T/xinput'"
	echo 'export XINPUT'
	[ "$XCLIENT" = none ] || echo "'$T/$XCLIENT' $CLIENT >/dev/null 2>&1 &"
	echo 'sleep 1'
} >"$REF"
{
	echo '#!/bin/sh'
	echo 'set -eu'
	echo "C='$CTL'"
	[ "$XCLIENT" = none ] || echo "'$T/$OURCLIENT' $CLIENT >/dev/null 2>&1 &"
	echo "sleep $SETTLE"
} >"$OURS"

MODS=
: >"$TMP/defaults"
: >"$TMP/ref-cursors"
: >"$TMP/ours-cursors"
NCURSOR=0
setmods() {
	echo "\"\$C\" mods ${MODS:-none} >/dev/null" >>"$OURS"
}
seconds() {
	awk -v ms="$1" 'BEGIN { printf "%.3f", ms / 1000 }'
}

while IFS= read -r line || [ -n "$line" ]; do
	line=${line%%#*}
	set -- $line
	[ $# -gt 0 ] || continue
	cmd=$1
	shift
	case "$cmd" in
	motion)
		echo "\"\$XINPUT\" motion $1 $2" >>"$REF"
		echo "\"\$C\" motion $1 $2 >/dev/null" >>"$OURS"
		;;
	down|up)
		echo "\"\$XINPUT\" $cmd $1" >>"$REF"
		act=press
		[ "$cmd" = up ] && act=release
		echo "\"\$C\" button $1 $act >/dev/null" >>"$OURS"
		;;
	key)
		echo "\"\$XINPUT\" key $1" >>"$REF"
		echo "\"\$C\" key $1 >/dev/null" >>"$OURS"
		;;
	keydown|keyup)
		echo "\"\$XINPUT\" $cmd $1" >>"$REF"
		case "$1" in
		Shift_L|Shift_R) m=shift ;;
		Control_L|Control_R) m=ctrl ;;
		Alt_L|Alt_R) m=alt ;;
		Super_L|Super_R) m=logo ;;
		*) m= ;;
		esac
		if [ -z "$m" ]; then
			[ "$cmd" = keyup ] || echo "\"\$C\" key $1 >/dev/null" >>"$OURS"
		elif [ "$cmd" = keydown ]; then
			# The modifier's own key press comes first, without the
			# modifier, as in X; sessions in progress see it.
			echo "\"\$C\" key $1 >/dev/null" >>"$OURS"
			MODS="$MODS $m"
			setmods
		else
			MODS=$(echo "$MODS" | sed "s/ $m//")
			setmods
		fi
		;;
	sleep)
		echo "\"\$XINPUT\" sleep $1" >>"$REF"
		echo "sleep $(seconds "$1")" >>"$OURS"
		;;
	client)
		echo "'$T/xsolid' $* >/dev/null 2>&1 &" >>"$REF"
		echo 'sleep 1' >>"$REF"
		c=$OURCLIENT
		[ "$c" != none ] || c=xsolid
		echo "'$T/$c' $* >/dev/null 2>&1 &" >>"$OURS"
		echo "sleep $SETTLE" >>"$OURS"
		;;
	ref)
		echo "${line#*ref }" >>"$REF"
		;;
	defaults)
		printf '%s\n' "${line#*defaults }" >>"$TMP/defaults"
		;;
	cursor)
		NCURSOR=$((NCURSOR + 1))
		echo "\"\$XINPUT\" sleep 100" >>"$REF"
		echo "'$T/xcursorname' >>'$TMP/ref-cursors'" >>"$REF"
		echo 'sleep 0.1' >>"$OURS"
		echo "\"\$C\" cursor >>'$TMP/ours-cursors'" >>"$OURS"
		;;
	ours)
		echo "\"\$C\" $* >/dev/null" >>"$OURS"
		;;
	shell)
		echo "${line#*shell }" >>"$REF"
		echo "${line#*shell }" >>"$OURS"
		;;
	*)
		echo "bad step: $line" >&2
		exit 2
		;;
	esac
done <"$TMP/steps"

# The reference session must outlive its capture.
echo '"$XINPUT" sleep 300' >>"$REF"
{
	echo 'sleep 0.3'
	echo "\"\$C\" capture '$ART/cmp-$NAME-ours.png' >/dev/null"
	echo 'sleep 0.3'
	echo '"$C" quit >/dev/null'
} >>"$OURS"
chmod +x "$REF" "$OURS"

# setup SIDE SOLID: an executable that runs HOME_SETUP, then writes the
# defaults steps into the user WindowMaker domain, starting from the
# global one so the reference's wmaker.inst does not run.
setup() {
	f=$TMP/setup-$1.sh
	{
		echo '#!/bin/sh'
		echo 'set -eu'
		[ -z "${HOME_SETUP:-}" ] || echo "'$HOME_SETUP'"
		if [ -s "$TMP/defaults" ]; then
			echo 'd=$WM_CONFIG'
			echo 'mkdir -p "$d"'
			echo "[ -e \"\$d/WindowMaker\" ] || cp '$ROOT/deps/wmaker-prefix/etc/WindowMaker/WindowMaker' \"\$d/WindowMaker\""
			while IFS= read -r kv; do
				key=${kv%% *}
				val=$(printf '%s' "${kv#* }" | sed "s|@SOLID@|$2|g; s|@DATA@|$ROOT/scripts/testdata|g; s/'/'\\\\''/g")
				echo "'$ROOT/deps/wmaker-prefix/bin/wdwrite' WindowMaker '$key' '$val'"
			done <"$TMP/defaults"
		fi
	} >"$f"
	chmod +x "$f"
}
setup ref "$T/xsolid"
setup ours "$T/$OURCLIENT"
[ "$NCURSOR" -eq 0 ] || [ -x "$T/xcursorname" ] || { echo "missing tools/xcursorname; run make -C tools" >&2; exit 2; }

# 1. The reference.
REF_KEEP=
[ -z "${KEEP_HOMES:-}" ] || REF_KEEP=$KEEP_HOMES/ref
REF_ENV=
[ "$NCURSOR" -eq 0 ] || REF_ENV=XCURSOR_THEME=Adwaita
PRELOAD=$T/nograb.so
MASKS=
for m in ${MASK:-}; do MASKS="$MASKS --mask $m"; done
HEADLESS=${W}x${H}
if [ -n "${HEADS:-}" ]; then
	[ -e "$T/fakexinerama.so" ] || { echo "missing tools/fakexinerama.so; run make -C tools" >&2; exit 2; }
	PRELOAD=$PRELOAD:$T/fakexinerama.so
	HEADLESS=$HEADS
	FAKE=
	hx=0
	for hd in $(echo "$HEADS" | tr ',' ' '); do
		hw=${hd%x*}
		hh=${hd#*x}
		FAKE="$FAKE${FAKE:+ }$hx,0,$hw,$hh"
		[ "$hh" -ge "$H" ] || MASKS="$MASKS --mask $hx,$hh,$hw,$((H - hh))"
		hx=$((hx + hw))
	done
	[ "$hx" -eq "$W" ] || { echo "HEADS $HEADS do not add up to $W wide" >&2; exit 2; }
	REF_ENV="$REF_ENV FAKE_XINERAMA=$(echo "$FAKE" | tr ' ' ';')"
fi
REF_ENV=$REF_ENV REF_HOME_SETUP=$TMP/setup-ref.sh REF_KEEP_HOME=$REF_KEEP REF_PRELOAD=$PRELOAD \
	"$ROOT/scripts/ref-capture.sh" "$ART/cmp-$NAME-ref.png" "$W" "$H" "$REF"

# 2. waystep, headless, with a fresh HOME.
mkdir "$TMP/home"
ours_home "$TMP/home"
HOME="$TMP/home" "$TMP/setup-ours.sh"
rm -f "$ART/cmp-$NAME-ours.png"
status=0
env -u DISPLAY HOME="$TMP/home" timeout 60 "$ROOT/zig-out/bin/waystep" --headless "$HEADLESS" --system-fontconfig \
	$XOPT -s "exec '$OURS' >'$TMP/steps.log' 2>&1" >"$TMP/waystep.log" 2>&1 || status=$?
[ -z "${KEEP_LOG:-}" ] || cp "$TMP/waystep.log" "$ART/cmp-$NAME-ours.log"
if [ -n "${KEEP_HOMES:-}" ]; then
	mkdir -p "$KEEP_HOMES/ours"
	cp -a "$TMP/home/." "$KEEP_HOMES/ours/"
fi
if [ $status -ne 0 ] || [ ! -s "$ART/cmp-$NAME-ours.png" ]; then
	tail -n 20 "$TMP/waystep.log" >&2
	cat "$TMP/steps.log" >&2 2>/dev/null || true
	echo "waystep failed" >&2
	exit 2
fi

# 3. The difference.
set -- "$ART/cmp-$NAME-ref.png" "$ART/cmp-$NAME-ours.png" "$ART/cmp-$NAME-diff.png"
[ -z "${REGION:-}" ] || set -- "$@" --region "$REGION"
status=0
"$T/pngdiff" "$@" $MASKS || status=$?
if [ "$NCURSOR" -gt 0 ]; then
	if cmp -s "$TMP/ref-cursors" "$TMP/ours-cursors"; then
		echo "cursors: $NCURSOR same: $(tr '\n' ' ' <"$TMP/ours-cursors")"
	else
		echo "cursors differ (reference, waystep):"
		paste "$TMP/ref-cursors" "$TMP/ours-cursors"
		[ "$status" -ne 0 ] || status=1
	fi
fi
exit "$status"
