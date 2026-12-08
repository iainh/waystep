#!/bin/sh
# Compares real Window Maker with waystep for miniwindows, application
# icons and the Dock, at 1024x768, and then the WMState both sessions
# saved when they ended.
#
# Usage: scripts/compare-icons.sh [SCENARIO...]
#
# Scenarios (all by default):
#   mini        miniaturize a window with its title bar button
#   appmini     the same for a window with an application (-a xsolid)
#   dock        a seeded WMState: the Dock holds a docked xsolid
#   launch      the seeded Dock; double-click the docked xsolid
#   twoapps     two applications and their icons
#   hideothers  twoapps, then Alt+double-click the first one's icon
#   ws-mini     a miniwindow, then a new workspace 2 from the Clip
#   ws-back     ws-mini, then back to workspace 1
#   settings-edit  the Dock icon's Docked Application Settings: Start,
#               Lock and a middle-click command, then OK
#
# Writes .amp/in/artifacts/cmp-icons-NAME-{ref,ours,diff}.png and prints
# the differing pixels and whether WMState is byte-identical. Exits 0 when
# every scenario matches (KEEP_STATE=1 keeps both WMState files there too), 1 otherwise, 2 on errors.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$ROOT/tools
PREFIX=$ROOT/deps/wmaker-prefix
[ -x "$T/solidapp" ] || { echo "missing tools/solidapp" >&2; exit 2; }
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/cmpicons.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

APP="'$T/solidapp'"
LAUNCH_ARGS="-g 300x200 -t Untitled -c ffffff -a xsolid"

# The seed: the stock WindowMaker domain (without it wmaker.inst writes a
# WMState of its own) and a WMState whose Dock holds xsolid.
SEED=$TMP/seed.sh
cat >"$SEED" <<EOF
#!/bin/sh
set -eu
d=\$HOME/GNUstep/Defaults
mkdir -p "\$d"
cp '$PREFIX/etc/WindowMaker/WindowMaker' "\$d/WindowMaker"
cat >"\$d/WMState" <<'STATE'
{
  Dock = {
    Applications = (
      {
        Command = "-";
        Name = Logo.WMDock;
        AutoLaunch = No;
        Forced = No;
        Position = "0,0";
        Lock = No;
      },
      {
        Command = "$T/solidapp $LAUNCH_ARGS";
        Name = xsolid.xsolid;
        AutoLaunch = No;
        Forced = No;
        Position = "0,1";
        Lock = No;
      }
    );
    Position = "960,0";
    Lowered = Yes;
  };
}
STATE
EOF
chmod +x "$SEED"

# scenario NAME: sets CLIENT, SEEDED and writes the steps to $TMP/NAME.
scenario() {
	SEEDED=
	CLIENT="-g 300x200 -t Untitled -c ffffff"
	s=$TMP/$1
	case "$1" in
	mini)
		printf 'motion 370 266\ndown 1\nup 1\nmotion 500 400\n' >"$s"
		;;
	appmini)
		CLIENT="$CLIENT -a xsolid"
		printf 'motion 370 266\ndown 1\nup 1\nmotion 500 400\n' >"$s"
		;;
	dock)
		SEEDED=1
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		printf 'motion 500 400\n' >"$s"
		;;
	launch)
		SEEDED=1
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		printf 'motion 990 96\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\nmotion 500 400\n' >"$s"
		;;
	settings-edit)
		# The Dock icon's "Settings..." panel: Start and Lock switched on,
		# "xy" typed as the middle-click command, OK. waystep has no panel
		# yet (it belongs to the panels area) and applies the same OK
		# through waystepctl.
		SEEDED=1
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		cat >"$s" <<'EOF'
ref "$XINPUT" motion 990 96
ref "$XINPUT" down 3
ref "$XINPUT" sleep 200
ref "$XINPUT" motion 960 208
ref "$XINPUT" sleep 200
ref "$XINPUT" up 3
ref "$XINPUT" sleep 500
ref "$XINPUT" motion 645 294
ref "$XINPUT" down 1
ref "$XINPUT" up 1
ref "$XINPUT" key x
ref "$XINPUT" key y
ref "$XINPUT" motion 530 198
ref "$XINPUT" down 1
ref "$XINPUT" up 1
ref "$XINPUT" motion 530 177
ref "$XINPUT" down 1
ref "$XINPUT" up 1
ref "$XINPUT" motion 733 472
ref "$XINPUT" down 1
ref "$XINPUT" up 1
ref "$XINPUT" sleep 500
ours icons appsettings 1 autolaunch=yes lock=yes paste=xy
motion 500 400
EOF
		;;
	ws-mini|ws-back)
		# Miniaturize, then Control-click the Clip's right arrow: a new
		# workspace 2 without the miniwindow and with its own Clip;
		# ws-back clicks the left arrow to return to workspace 1.
		CLIENT="$CLIENT -a xsolid"
		{
			printf 'motion 370 266\ndown 1\nup 1\nsleep 300\n'
			printf 'motion 60 3\nkeydown Control_L\ndown 1\nup 1\nkeyup Control_L\nsleep 2500\n'
			[ "$1" = ws-mini ] || printf 'motion 3 60\ndown 1\nup 1\nsleep 2500\n'
			printf 'motion 500 400\n'
		} >"$s"
		;;
	twoapps)
		CLIENT="-t First -c ffffff -a appa"
		printf "client -g 200x150 -t Second -c 80c0ff -a appb\nmotion 500 400\n" >"$s"
		;;
	hideothers)
		CLIENT="-t First -c ffffff -a appa"
		printf "client -g 200x150 -t Second -c 80c0ff -a appb\nmotion 32 736\nkeydown Alt_L\ndown 1\nup 1\ndown 1\nup 1\nkeyup Alt_L\nmotion 500 400\nsleep 500\n" >"$s"
		;;
	*)
		echo "unknown scenario: $1" >&2
		exit 2
		;;
	esac
}

[ $# -gt 0 ] || set -- mini appmini dock launch twoapps hideothers settings-edit ws-mini ws-back
result=0
for name in "$@"; do
	scenario "$name"
	homes=$TMP/homes-$name
	setup=
	[ -z "$SEEDED" ] || setup=$SEED
	st=0
	HOME_SETUP=$setup KEEP_HOMES=$homes "$ROOT/scripts/compare-input.sh" "icons-$name" 1024x768 \
		"$CLIENT" "$TMP/$name" >"$TMP/$name.log" 2>&1 || st=$?
	pixels=$(grep -o '[0-9]* differing pixels' "$TMP/$name.log" || true)
	if [ $st -eq 2 ] || [ -z "$pixels" ]; then
		cat "$TMP/$name.log" >&2
		echo "$name: error"
		result=2
		continue
	fi
	ref=$homes/ref/GNUstep/Defaults/WMState
	ours=$homes/ours/GNUstep/Defaults/WMState
	if [ -n "${KEEP_STATE:-}" ]; then
		cp "$ref" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ref.WMState" 2>/dev/null || true
		cp "$ours" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ours.WMState" 2>/dev/null || true
	fi
	if [ -f "$ref" ] && [ -f "$ours" ] && cmp -s "$ref" "$ours"; then
		state="WMState identical"
	else
		state="WMState differs"
		cp "$ref" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ref.WMState" 2>/dev/null || true
		cp "$ours" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ours.WMState" 2>/dev/null || true
		[ $result -eq 2 ] || result=1
	fi
	[ $st -eq 0 ] || { [ $result -eq 2 ] || result=1; }
	echo "$name: $pixels, $state"
done
exit $result
