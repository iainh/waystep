#!/bin/sh
# Compares the workspace pager (wsmap.c) in real Window Maker and waystep.
#
# Usage: scripts/compare-pager.sh two|four [WxH]
#   two   two workspaces, both visited; the pager opens on workspace 1,
#         then a click on workspace 2 selects it
#   four  four workspaces restored from WMState, a window on workspace 1;
#         the pager opens on workspace 2, so workspaces 3 and 4, never
#         visited, have no miniature and show "?"
#
# Both sessions start from a seeded HOME: the global Defaults/WindowMaker
# with EnableWorkspacePager = YES and WorkspaceMapKey = F9, plus a WMState
# for four, and both open the pager with F9. The slide runs at
# IconSlideSpeed = fast with each step held STEP_MS (default 500) so it can
# be captured: the reference runs wmaker with tools/slowsleep.so, which
# stretches its wusleep calls, and tools/xslidecap grabs the server and
# captures each new pager position; waystep uses `workspace pager delay
# STEP_MS` and captures halfway through each step. Captures:
#   show-NN    each position while the pager slides up
#   shown      1 s after the slide: painted, "?" for missing miniatures
#   hide-NN    each position while it slides away after Escape
#   hidden     after it is gone
#   select     (two) 150 ms after clicking workspace 2: the name display
#   selected   (two) 1500 ms after the click
# The reference's last show frame (at the final position, before the
# widgets paint) and its first hide frame (before Escape) are not
# compared. Writes .amp/in/artifacts/pager-NAME-STEP-{ref,ours,diff}.png.
# Exits 0 when every compared capture matches, 1 otherwise, 2 on error.
set -eu

[ $# -ge 1 ] || { echo "usage: $0 two|four [WxH]" >&2; exit 2; }
NAME=$1
SIZE=${2:-1024x768}
W=${SIZE%x*}
H=${SIZE#*x}
case "$W$H" in *[!0-9]*|'') echo "bad size: $SIZE" >&2; exit 2 ;; esac
D=${STEP_MS:-500}
case "$D" in *[!0-9]*|'') echo "bad STEP_MS: $D" >&2; exit 2 ;; esac
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl
[ -x "$ROOT/zig-out/bin/waystep" ] && [ -x "$CTL" ] || { echo "missing zig-out/bin; run zig build" >&2; exit 2; }
for t in xsolid wlsolid xinput xcapture pngdiff xslidecap slowsleep.so; do
	[ -e "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/pagercmp.XXXXXX")
trap '[ -n "${KEEP:-}" ] || rm -rf "${TMP:?}"' EXIT
mkdir "$TMP/ref" "$TMP/ours" "$TMP/home"
SLOW=$TMP/slowsleep

# Workspace 2's button in the two-workspace pager (info_text_font, Sans
# bold at 12 pixels, is 14 pixels high).
FH=14
MW=$((W / 10)) MH=$((H / 10))
TOP=$((H - (FH + MH + 24) - 5))
SPACE=$(((W - 2 * MW) / 3))
BX=$((MW + 2 * SPACE + MW / 2))
BY=$((TOP + 5 + 12 + FH + MH / 2))

# Installing Defaults/WindowMaker also keeps wmaker from running
# wmaker.inst, which would replace a seeded WMState.
WD=$ROOT/deps/wmaker-prefix/bin/wdwrite
cat >"$TMP/seed" <<EOF
#!/bin/sh
set -eu
mkdir -p "\$HOME/GNUstep/Defaults"
cp '$ROOT/deps/wmaker-prefix/etc/WindowMaker/WindowMaker' "\$HOME/GNUstep/Defaults/"
'$WD' WindowMaker EnableWorkspacePager YES
'$WD' WindowMaker WorkspaceMapKey F9
EOF
case $NAME in
two)
	REFSETUP="\$X/xinput motion 60 3 keydown Control_L click 1 keyup Control_L sleep 1500
\$X/xinput motion 3 60 click 1 sleep 1500"
	OURSETUP="\$C mods ctrl; \$C motion 60 3; \$C button 1 click; \$C mods none; sleep 1.5
\$C motion 3 60; \$C button 1 click; sleep 1.5"
	;;
four)
	cat >>"$TMP/seed" <<'EOF'
cat >"$HOME/GNUstep/Defaults/WMState" <<'END'
{
  Workspaces = (
    {Name = "Workspace 1";},
    {Name = "Workspace 2";},
    {Name = "Workspace 3";},
    {Name = "Workspace 4";}
  );
}
END
EOF
	REFSETUP="\$X/xsolid -g 300x200 -t Untitled -c ffffff >/dev/null 2>&1 & sleep 1
\$X/xinput motion 60 3 click 1 sleep 1500"
	OURSETUP="\$X/wlsolid -g 300x200 -t Untitled -c ffffff >/dev/null 2>&1 & sleep 1
\$C motion 60 3; \$C button 1 click; sleep 1.5"
	;;
*) echo "unknown scenario $NAME" >&2; exit 2 ;;
esac
chmod +x "$TMP/seed"

REFSELECT= OURSELECT=
if [ "$NAME" = two ]; then
	REFSELECT="\$X/xinput key F9 sleep 500 motion $BX $BY click 1 sleep 150
\$X/xcapture \$DISPLAY \$O/select.png >/dev/null
\$X/xinput sleep 1350
\$X/xcapture \$DISPLAY \$O/selected.png >/dev/null"
	OURSELECT="\$C key F9; sleep 0.5; \$C motion $BX $BY; \$C button 1 click
sleep 0.15; \$C capture \$O/select.png
sleep 1.35; \$C capture \$O/selected.png"
fi

# 1. The reference.
cat >"$TMP/hook" <<EOF
#!/bin/sh
X='$T'
O='$TMP/ref'
$REFSETUP
echo $D >'$SLOW'
\$X/xslidecap wsmap \$O/show $((5 * D + 1000)) >\$O/show.txt &
P=\$!
\$X/xinput sleep 200 key F9
wait \$P
\$X/xinput sleep 1000
\$X/xcapture \$DISPLAY \$O/shown.png >/dev/null
\$X/xslidecap wsmap \$O/hide $((5 * D + 1000)) >\$O/hide.txt &
P=\$!
\$X/xinput sleep 200 key Escape
wait \$P
rm -f '$SLOW'
\$X/xinput sleep 500
\$X/xcapture \$DISPLAY \$O/hidden.png >/dev/null
$REFSELECT
EOF
chmod +x "$TMP/hook"
REF_HOME_SETUP=$TMP/seed REF_PRELOAD=$T/slowsleep.so SLOWSLEEP_FILE=$SLOW \
	"$ROOT/scripts/ref-capture.sh" "$TMP/ref/final.png" "$W" "$H" "$TMP/hook" >/dev/null

# 2. waystep.
HALF=$(printf '%d.%03d' $((D / 2000)) $((D / 2 % 1000)))
STEP=$(printf '%d.%03d' $((D / 1000)) $((D % 1000)))
cat >"$TMP/ours.sh" <<EOF
#!/bin/sh
C='$CTL'
X='$T'
O='$TMP/ours'
exec >/dev/null 2>&1
sleep 0.5
$OURSETUP
\$C workspace pager delay $D
sleep 0.2
\$C key F9
sleep $HALF
for k in 00 01 02 03; do \$C capture \$O/show-\$k.png; sleep $STEP; done
sleep 1
\$C capture \$O/shown.png
sleep 0.2
\$C key Escape
sleep $HALF
for k in 00 01 02 03; do \$C capture \$O/hide-\$k.png; sleep $STEP; done
\$C workspace pager delay default
sleep 0.5
\$C capture \$O/hidden.png
$OURSELECT
sleep 0.2; \$C quit
EOF
chmod +x "$TMP/ours.sh"
HOME=$TMP/home "$TMP/seed"
(cd "$ROOT" && env HOME="$TMP/home" timeout 120 ./zig-out/bin/waystep --headless "${W}x${H}" --system-fontconfig \
	-s "exec '$TMP/ours.sh'") >"$TMP/waystep.log" 2>&1 || { tail -n 20 "$TMP/waystep.log" >&2; exit 2; }

# 3. The differences.
status=0
cmp_one() { # STEP REF OURS
	P=$ART/pager-$NAME-$1
	if [ ! -f "$2" ] || [ ! -f "$3" ]; then
		echo "$1: missing capture"
		status=1
		return
	fi
	cp "$2" "$P-ref.png"
	cp "$3" "$P-ours.png"
	printf '%-10s ' "$1:"
	r=0
	"$T/pngdiff" "$P-ref.png" "$P-ours.png" "$P-diff.png" >"$TMP/diff.txt" 2>&1 || r=$?
	tail -n 1 "$TMP/diff.txt"
	[ "$r" -eq 0 ] || status=1
}
# Every reference show position but the last (unpainted).
n=$(wc -l <"$TMP/ref/show.txt")
echo "reference show positions: $(cut -d' ' -f3 "$TMP/ref/show.txt" | tr '\n' ' ')"
k=0
while [ $((k + 1)) -lt "$n" ]; do
	kk=$(printf %02d $k)
	cmp_one "show-$kk" "$TMP/ref/show-$kk.png" "$TMP/ours/show-$kk.png"
	k=$((k + 1))
done
cmp_one shown "$TMP/ref/shown.png" "$TMP/ours/shown.png"
# Reference hide frames but the first (the pager before Escape).
n=$(wc -l <"$TMP/ref/hide.txt")
echo "reference hide positions: $(cut -d' ' -f3 "$TMP/ref/hide.txt" | tr '\n' ' ')"
k=1
while [ $k -lt "$n" ]; do
	r=$(printf %02d $k) o=$(printf %02d $((k - 1)))
	cmp_one "hide-$o" "$TMP/ref/hide-$r.png" "$TMP/ours/hide-$o.png"
	k=$((k + 1))
done
cmp_one hidden "$TMP/ref/hidden.png" "$TMP/ours/hidden.png"
if [ "$NAME" = two ]; then
	cmp_one select "$TMP/ref/select.png" "$TMP/ours/select.png"
	cmp_one selected "$TMP/ref/selected.png" "$TMP/ours/selected.png"
fi
exit $status
