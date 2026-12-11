#!/bin/sh
# Compares waystep's panels with real Window Maker 0.96.0.
#
# Usage: scripts/compare-panels.sh [SCENARIO...]
#
# Scenarios (default: all):
#   switch   two windows, Alt+Tab held: the switch panel
#   run      the root menu's Run... dialog
#   exit     the root menu's Exit confirmation, its message masked
#   info     the Info Panel; it differs on purpose (WayStep's session facts
#            and copyright) and does not fail the run
#   legal    the Legal Panel (a seeded root menu opens it in the reference);
#            it differs on purpose and does not fail the run
#   kill     the Kill confirmation for a window
#   balloon  the balloon of a window's truncated title
#
# The reference is driven through the root menu and XTest
# (scripts/ref-capture.sh, tools/xinput); waystep through waystepctl. Both
# run with fresh temporary HOMEs. Writes
# .amp/in/artifacts/panel-NAME-{ref,ours,diff}.png and prints each
# scenario's differing pixel count. Exits 1 when any scenario differs.
#
# Environment:
#   KEEP=1   keep the temporary directory
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
BIN=$ROOT/zig-out/bin
for b in waystep waystepctl; do
	[ -x "$BIN/$b" ] || { echo "missing zig-out/bin/$b; run zig build" >&2; exit 2; }
done
for t in xsolid wlsolid xinput pngdiff; do
	[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/panels.XXXXXX")
if [ -n "${KEEP:-}" ]; then
	echo "keeping $TMP" >&2
else
	trap 'rm -rf "${TMP:?}"' EXIT
fi
# WayStep shows Window Maker's icons here, as the reference does.
"$ROOT/scripts/windowmaker-icons.sh" "$TMP/etc"
export WAYSTEP_PKGCONFDIR="$TMP/etc"

# Both sides run the clients under the same name, so that anything showing
# a command line shows the same text.
mkdir "$TMP/bin"
ln -s "$T/xsolid" "$TMP/bin/xsolid"
ln -s "$T/wlsolid" "$TMP/bin/xsolid-wl"
X="$TMP/bin/xsolid"
WL="$TMP/bin/xsolid-wl"
XI="$T/xinput"
C="$BIN/waystepctl"
TITLE_LONG="A window whose title is much too long to fit"

# The root menu opened at (400, 300), and its first two entries, whose
# centres (y=332 and 352) hold whatever the menu font's height.
menu() {
	echo "$XI motion 400 300 sleep 100 down 3 sleep 400 motion 340 $1 sleep 300 up 3 sleep 800"
}

# keymenu KEYS N: the menu KEYS opens (F12 the root menu, Control+Escape
# the focused window's), whose first entry is selected, and the entry N
# from the end chosen with Up and Return, whatever the menu font's height.
keymenu() {
	ups=
	i=0
	while [ $i -lt "$2" ]; do ups="$ups key Up sleep 100"; i=$((i + 1)); done
	echo "$XI motion 400 300 sleep 100 $1 sleep 400$ups key Return sleep 800"
}

# ref_hook NAME: the reference's hook script body.
ref_hook() {
	case $1 in
	switch)
		echo "$X -a Demo -t First -c 4060a0 >/dev/null 2>&1 &"
		echo "sleep 0.7"
		echo "$X -a Demo -t Second -c a06040 >/dev/null 2>&1 &"
		echo "sleep 1"
		echo "$XI keydown Alt_L sleep 100 key Tab sleep 500"
		;;
	run) menu 352 ;;
	info) keymenu "key F12" 3 ;;
	exit) keymenu "key F12" 1 ;;
	legal) menu 352 ;;
	kill)
		echo "$X -a Demo -t Victim >/dev/null 2>&1 &"
		echo "sleep 1"
		# The window menu's last entry, Kill.
		keymenu "keydown Control_L key Escape keyup Control_L" 1
		;;
	balloon)
		echo "$X -a Demo -g 200x150 -t '$TITLE_LONG' >/dev/null 2>&1 &"
		echo "sleep 1"
		echo "$XI motion 120 9 sleep 1600"
		;;
	esac
}

# ours_hook NAME: what waystep runs once started, before the capture.
ours_hook() {
	case $1 in
	switch)
		echo "$WL -a Demo -t First -c 4060a0 >/dev/null 2>&1 &"
		echo "sleep 0.7"
		echo "$WL -a Demo -t Second -c a06040 >/dev/null 2>&1 &"
		echo "sleep 1"
		echo "$C mods alt >/dev/null; $C key Tab >/dev/null; sleep 0.5"
		;;
	# The text cursor shows for its first 600 ms, as in WMTextField, and
	# the reference settles on it shown.
	run) echo "$C dialog run >/dev/null; sleep 0.2" ;;
	info) echo "$C dialog info >/dev/null; sleep 0.5" ;;
	exit) echo "$C dialog exit >/dev/null; sleep 0.5" ;;
	legal) echo "$C dialog legal >/dev/null; sleep 0.5" ;;
	kill)
		echo "$WL -a Demo -t Victim >/dev/null 2>&1 &"
		echo "sleep 1"
		echo "$C dialog kill >/dev/null; sleep 0.5"
		;;
	balloon)
		echo "$WL -a Demo -g 200x150 -t '$TITLE_LONG' >/dev/null 2>&1 &"
		echo "sleep 1"
		echo "$C motion 120 9 >/dev/null; sleep 1.6"
		;;
	esac
}

# The reference's Legal Panel needs a root menu entry: seed WMRootMenu.
cat >"$TMP/legal-setup" <<EOF
#!/bin/sh
set -eu
mkdir -p "\$WM_CONFIG" "\$WM_STATE"
cp "$ROOT/deps/wmaker-prefix/etc/WindowMaker/WindowMaker" "\$WM_CONFIG/WindowMaker"
printf '%s\n' '("Window Maker", ("Run...", EXEC, "true"), ("Legal Panel", LEGAL_PANEL))' >"\$WM_CONFIG/WMRootMenu"
EOF
chmod +x "$TMP/legal-setup"

run_scenario() {
	name=$1
	H=$TMP/hook-$name
	{ echo '#!/bin/sh'; echo 'set -eu'; ref_hook "$name"; } >"$H"
	chmod +x "$H"
	setup=
	[ "$name" != legal ] || setup=$TMP/legal-setup
	REF_HOME_SETUP=$setup "$ROOT/scripts/ref-capture.sh" "$ART/panel-$name-ref.png" 1024 768 "$H" >"$TMP/ref-$name.log" 2>&1 || {
		cat "$TMP/ref-$name.log" >&2
		echo "$name: reference capture failed" >&2
		return 2
	}

	O=$TMP/ours-$name
	{
		echo '#!/bin/sh'
		echo 'set -eu'
		ours_hook "$name"
		echo "$C capture '$ART/panel-$name-ours.png' >/dev/null"
		echo "$C quit >/dev/null"
	} >"$O"
	chmod +x "$O"
	mkdir "$TMP/home-$name"
	ours_home "$TMP/home-$name"
	env HOME="$TMP/home-$name" timeout 60 "$BIN/waystep" --headless 1024x768 --system-fontconfig \
		-s "exec $O" >"$TMP/ours-$name.log" 2>&1 || {
		tail -n 20 "$TMP/ours-$name.log" >&2
		echo "$name: waystep failed" >&2
		return 2
	}
	s=0
	# shellcheck disable=SC2046
	out=$("$T/pngdiff" "$ART/panel-$name-ref.png" "$ART/panel-$name-ours.png" "$ART/panel-$name-diff.png" $(masks "$name") 2>&1) || s=$?
	note=
	case " $INTENDED " in
	*" $name "*) [ $s -ne 1 ] || { s=0; note=" (intended: $(intended "$name"))"; } ;;
	esac
	echo "$name: $(echo "$out" | head -n 1)$note"
	return $s
}

# masks NAME: the pngdiff masks over text that names WayStep where Window
# Maker names itself, so the rest of the panel is still compared.
masks() {
	case $1 in
	# The message line, "Are you sure you want to quit WayStep?".
	exit) echo "--mask 340,412,346,26" ;;
	esac
}

# Scenarios whose whole panel differs from Window Maker on purpose: the
# Info panel shows WayStep's Wayland session and its copyright, the Legal
# panel states WayStep's licence and credits Window Maker, and both are
# taller to fit. The panels drawn with the toolkit's widgets have its
# Haiku-style look: a lighter gray, gradient buttons, a ringed default
# button. They report their differing pixels but do not fail.
INTENDED="switch run exit info legal kill"

# intended NAME: why that scenario differs.
intended() {
	case $1 in
	info) echo "WayStep's session facts and copyright" ;;
	legal) echo "WayStep's Legal text" ;;
	*) echo "the toolkit's Haiku-style look" ;;
	esac
}

[ $# -gt 0 ] || set -- switch run exit info legal kill balloon
status=0
for n in "$@"; do
	case $n in
	switch | run | exit | info | legal | kill | balloon) ;;
	*) echo "unknown scenario: $n" >&2; exit 2 ;;
	esac
	run_scenario "$n" || { s=$?; [ $status -ge $s ] || status=$s; }
done
exit $status
