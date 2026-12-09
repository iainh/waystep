#!/bin/sh
# Compares changing workspace with the Clip in real Window Maker and waystep.
#
# Usage: scripts/compare-workspace.sh NAME WxH [client args...]
#   e.g. scripts/compare-workspace.sh empty 1024x768
#        scripts/compare-workspace.sh window 1024x768 -g 700x500 -t Untitled -c ffffff
#
# Both sides start with one workspace, optionally with one solid-colour
# client (tools/xsolid and tools/wlsolid, as compare.sh). The script holds
# the Clip's right arrow without Control (one workspace: releasing changes
# nothing), Control-clicks it, which creates workspace 2 and changes to it,
# then clicks the left arrow to go back. Captures:
#   pushed     while the right arrow is held
#   show       150 ms after the Control-click: the name at full strength
#   fade-N     a burst of captures from about 350 ms on, while the name fades
#   after      1500 ms after the Control-click: workspace 2 and its Clip
#   back-show  150 ms after the second click: "Workspace 1" over workspace 1
#   back       1500 ms after the second click: workspace 1 again
# pushed, show, after, back-show and back are compared directly. Fade
# timing does not repeat to the millisecond, so each distinct reference
# fade frame is looked up among all of waystep's fade captures and counted
# as matched when one of them is identical.
#
# Both HOMEs are seeded with the global Defaults/WindowMaker; with
# POSITION set (a WorkspaceNameDisplayPosition such as topright) it is
# written there too, so each side reads it at startup. EXTRA holds more
# defaults for the WindowMaker domain, one "KEY VALUE" per line, VALUE a
# property list such as (vgradient, red, blue).
#
# Writes .amp/in/artifacts/ws-NAME-STEP-{ref,ours,diff}.png. Exits 0 when
# every capture and every distinct fade frame matches, 1 otherwise, 2 on
# error.
set -eu

[ $# -ge 2 ] || { echo "usage: $0 NAME WxH [client args...]" >&2; exit 2; }
NAME=$1
SIZE=$2
shift 2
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
for t in xsolid wlsolid xinput xcapture pngdiff; do
	[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/wscmp.XXXXXX")
trap '[ -n "${KEEP:-}" ] || rm -rf "${TMP:?}"' EXIT
# WayStep shows Window Maker's icons here, as the reference does.
"$ROOT/scripts/windowmaker-icons.sh" "$TMP/etc"
export WAYSTEP_PKGCONFDIR="$TMP/etc"
mkdir "$TMP/ref" "$TMP/ours" "$TMP/home"
FADE_SHOTS=40

# quote ARG: ARG as one single-quoted shell word.
quote() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}
ARGS=
for a in "$@"; do ARGS="$ARGS $(quote "$a")"; done
REFCLIENT= OURCLIENT=
if [ $# -gt 0 ]; then
	REFCLIENT="'$T/xsolid'$ARGS >/dev/null 2>&1 & sleep 1"
	OURCLIENT="'$T/wlsolid'$ARGS >/dev/null 2>&1 & sleep 1"
fi

# The seed for both HOMEs. Installing Defaults/WindowMaker also keeps
# wmaker from running wmaker.inst.
WD=$ROOT/deps/wmaker-prefix/bin/wdwrite
{
	echo '#!/bin/sh'
	echo 'set -eu'
	echo 'mkdir -p "$WM_CONFIG" "$WM_STATE"'
	echo "cp '$ROOT/deps/wmaker-prefix/etc/WindowMaker/WindowMaker' \"\$WM_CONFIG/\""
	[ -z "${POSITION:-}" ] || echo "'$WD' WindowMaker WorkspaceNameDisplayPosition $(quote "$POSITION")"
	printf '%s\n' "${EXTRA:-}" | while read -r key value; do
		[ -z "$key" ] || echo "'$WD' WindowMaker $(quote "$key") $(quote "$value")"
	done
} >"$TMP/seed"
chmod +x "$TMP/seed"

# 1. The reference: the hook clicks and captures on its own schedule.
cat >"$TMP/hook" <<EOF
#!/bin/sh
X='$T'
O='$TMP/ref'
$REFCLIENT
\$X/xinput motion 60 3 down 1 sleep 100
\$X/xcapture \$DISPLAY \$O/pushed.png >/dev/null
\$X/xinput up 1 sleep 100
\$X/xinput motion 60 3 keydown Control_L click 1 keyup Control_L sleep 150
\$X/xcapture \$DISPLAY \$O/show.png >/dev/null
\$X/xinput sleep 240
i=0
while [ \$i -lt $FADE_SHOTS ]; do \$X/xcapture \$DISPLAY \$O/fade-\$i.png >/dev/null; i=\$((i + 1)); done
\$X/xinput sleep 1100
\$X/xcapture \$DISPLAY \$O/after.png >/dev/null
\$X/xinput motion 3 60 click 1 sleep 150
\$X/xcapture \$DISPLAY \$O/back-show.png >/dev/null
\$X/xinput sleep 1350
\$X/xcapture \$DISPLAY \$O/back.png >/dev/null
EOF
chmod +x "$TMP/hook"
REF_HOME_SETUP=$TMP/seed "$ROOT/scripts/ref-capture.sh" "$TMP/ref/final.png" "$W" "$H" "$TMP/hook" >/dev/null

# 2. waystep: the same through the control socket.
cat >"$TMP/ours.sh" <<EOF
#!/bin/sh
C='$CTL'
O='$TMP/ours'
exec >/dev/null 2>&1
ms() { sleep \$(printf '0.%03d' "\$1"); }
sleep 0.5
$OURCLIENT
\$C motion 60 3; \$C button 1 press
ms 100; \$C capture \$O/pushed.png
ms 50; \$C button 1 release
ms 100
\$C mods ctrl; \$C motion 60 3; \$C button 1 click; \$C mods none
ms 150; \$C capture \$O/show.png
# Each capture takes about as long as a fade step, so start early.
ms 160
i=0
while [ \$i -lt $FADE_SHOTS ]; do \$C capture \$O/fade-\$i.png; sleep 0.008; i=\$((i + 1)); done
sleep 1.1; \$C capture \$O/after.png
\$C motion 3 60; \$C button 1 click
ms 150; \$C capture \$O/back-show.png
sleep 1.35; \$C capture \$O/back.png
sleep 0.2; \$C quit
EOF
chmod +x "$TMP/ours.sh"
ours_home "$TMP/home"
HOME=$TMP/home "$TMP/seed"
(cd "$ROOT" && env HOME="$TMP/home" timeout 120 ./zig-out/bin/waystep --headless "${W}x${H}" --system-fontconfig \
	-s "exec '$TMP/ours.sh'") >"$TMP/waystep.log" 2>&1 || { tail -n 20 "$TMP/waystep.log" >&2; exit 2; }

# 3. The differences.
status=0
for s in pushed show after back-show back; do
	P=$ART/ws-$NAME-$s
	[ -f "$TMP/ref/$s.png" ] && [ -f "$TMP/ours/$s.png" ] || { echo "$s: missing capture"; status=1; continue; }
	cp "$TMP/ref/$s.png" "$P-ref.png"
	cp "$TMP/ours/$s.png" "$P-ours.png"
	printf '%-10s ' "$s:"
	r=0
	"$T/pngdiff" "$P-ref.png" "$P-ours.png" "$P-diff.png" >"$TMP/diff.txt" 2>&1 || r=$?
	tail -n 1 "$TMP/diff.txt"
	[ "$r" -eq 0 ] || status=1
done

# Fade: the distinct reference frames (by checksum), each looked up among ours.
for f in "$TMP"/ref/fade-*.png; do echo "$(cksum <"$f" | cut -d' ' -f1) $f"; done | sort -u -k1,1 >"$TMP/reffade"
matched=0 total=0
while read -r sum f; do
	total=$((total + 1))
	hit=
	for o in "$TMP"/ours/fade-*.png; do
		if "$T/pngdiff" "$f" "$o" >/dev/null 2>&1; then hit=$o; break; fi
	done
	if [ -n "$hit" ]; then
		matched=$((matched + 1))
	else
		echo "fade frame $(basename "$f"): UNMATCHED"
		cp "$f" "$ART/ws-$NAME-unmatched-$(basename "$f")"
		status=1
	fi
done <"$TMP/reffade"
echo "fade: $matched of $total distinct reference frames matched exactly"
exit $status
