#!/bin/sh
# Compares real Window Maker with waystep for X dockapps (tools/xdockapp
# through XWayland on waystep's side) at 1024x768, and then the WMState
# both sessions saved when they ended.
#
# Usage: scripts/compare-dockapps.sh [SCENARIO...]
#
# Scenarios (all by default):
#   undocked    a dockapp: its icon window on a tile in the icon yard
#   noiconwin   a dockapp without an icon window: an ordinary tile
#   bigicon     an 80x40 icon window, larger than the tile
#   click       click the icon window: the dockapp gets it and turns green
#   edgeclick   click the tile outside the icon window: the tile takes it
#   altclick    Alt+click the icon window: Window Maker's grab takes it
#   menu        Button3 on the tile outside the icon window, held
#   quit        the undocked dockapp exits: its tile goes away
#   drag        drag the tile by its edge into the Dock
#   clipdrag    drag the tile into the Clip
#   docked      a seeded WMState whose Dock auto-launches the dockapp
#   dockmenu    docked, then Button3 on the docked tile's edge, held
#   exited      docked, then the dockapp exits
#   relaunch    exited, then double-click the docked tile
#   mapfirst    a dockapp that maps its icon window before its main window
#   clipauto    a seeded WMState whose workspace 2 Clip auto-launches the
#               dockapp, seen from workspace 1; clipauto-ws2 switches to
#               workspace 2 with the Clip's right arrow
#   drop        drag, then tools/xdndsend drops a file on the docked tile:
#               accepted, and left to the dockapp (nothing runs)
#   dropaware   the same with an XdndAware icon window: refused
#
# Writes .amp/in/artifacts/cmp-dockapp-NAME-{ref,ours,diff}.png and
# prints the differing pixels, whether WMState is byte-identical and
# whether the icon windows sit the same in the X window tree
# (tools/xtree: their parent, geometry and map state), and for drops,
# how tools/xdndsend saw them end.
# Exits 0 when every scenario matches, 1 otherwise, 2 on errors.
# KEEP_STATE=1 keeps both WMState files in .amp/in/artifacts.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$ROOT/tools
PREFIX=$ROOT/deps/wmaker-prefix
for t in xdockapp xtree xdndsend; do
	[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ROOT/.amp/in/artifacts"
TMP=$(mktemp -d "$ROOT/.amp/in/cmpdockapps.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

APP="$T/xdockapp -a probe"

# The stock WindowMaker domain, so neither side runs wmaker.inst.
SEED_BASE=$TMP/seed-base.sh
cat >"$SEED_BASE" <<EOF
#!/bin/sh
set -eu
mkdir -p "\$WM_CONFIG" "\$WM_STATE"
cp '$PREFIX/etc/WindowMaker/WindowMaker' "\$WM_CONFIG/WindowMaker"
EOF
chmod +x "$SEED_BASE"

# The stock domain and a Dock that auto-launches the dockapp.
SEED_DOCK=$TMP/seed-dock.sh
cat >"$SEED_DOCK" <<EOF
#!/bin/sh
set -eu
'$SEED_BASE'
cat >"\$WM_STATE/WMState" <<'STATE'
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
        Command = "$APP";
        Name = probe.DockApp;
        AutoLaunch = Yes;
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
chmod +x "$SEED_DOCK"

# The stock domain and two workspaces whose second Clip auto-launches the
# dockapp.
SEED_CLIP=$TMP/seed-clip.sh
cat >"$SEED_CLIP" <<EOF
#!/bin/sh
set -eu
'$SEED_BASE'
cat >"\$WM_STATE/WMState" <<'STATE'
{
  Workspaces = (
    {
      Clip = { Applications = (); Lowered = Yes; };
      Name = "Workspace 1";
    },
    {
      Clip = {
        Applications = (
          {
            Command = "$APP";
            Name = probe.DockApp;
            AutoLaunch = Yes;
            Forced = No;
            Position = "0,1";
            Lock = No;
          }
        );
        Lowered = Yes;
      };
      Name = "Workspace 2";
    }
  );
}
STATE
EOF
chmod +x "$SEED_CLIP"

# scenario NAME: sets CLIENT, SETUP and XCLIENT and writes the steps to
# $TMP/NAME.
scenario() {
	CLIENT="-a probe"
	SETUP=$SEED_BASE
	XCLIENT=xdockapp
	s=$TMP/$1
	# The undocked tile is at 0,704 and its 48x48 icon window at 8,712.
	case "$1" in
	undocked)
		printf 'motion 500 400\n' >"$s"
		;;
	noiconwin)
		CLIENT="$CLIENT -n"
		printf 'motion 500 400\n' >"$s"
		;;
	bigicon)
		CLIENT="$CLIENT -g 80x40"
		printf 'motion 500 400\n' >"$s"
		;;
	click)
		printf 'motion 30 735\ndown 1\nup 1\nsleep 300\nmotion 500 400\n' >"$s"
		;;
	edgeclick)
		printf 'motion 3 707\ndown 1\nup 1\nsleep 300\nmotion 500 400\n' >"$s"
		;;
	altclick)
		printf 'motion 30 735\nkeydown Alt_L\ndown 1\nup 1\nkeyup Alt_L\nsleep 300\nmotion 500 400\n' >"$s"
		;;
	menu)
		printf 'motion 3 707\ndown 3\nsleep 500\n' >"$s"
		;;
	quit)
		printf 'shell pkill -x xdockapp || true\nsleep 1000\nmotion 500 400\n' >"$s"
		;;
	drag)
		# The Dock's second slot is at 960,64.
		printf 'motion 3 707\ndown 1\nmotion 40 600\nmotion 600 300\nmotion 950 90\nmotion 963 67\nsleep 200\nup 1\nsleep 300\nmotion 500 400\n' >"$s"
		;;
	clipdrag)
		# The Clip's slot below it is at 0,64.
		printf 'motion 3 707\ndown 1\nmotion 20 600\nmotion 10 200\nmotion 5 90\nmotion 3 67\nsleep 200\nup 1\nsleep 300\nmotion 500 400\n' >"$s"
		;;
	docked)
		SETUP=$SEED_DOCK
		XCLIENT=none
		printf 'sleep 1500\nmotion 500 400\n' >"$s"
		;;
	dockmenu)
		SETUP=$SEED_DOCK
		XCLIENT=none
		printf 'sleep 1500\nmotion 963 67\ndown 3\nsleep 500\n' >"$s"
		;;
	exited)
		SETUP=$SEED_DOCK
		XCLIENT=none
		printf 'sleep 1500\nshell pkill -x xdockapp || true\nsleep 1000\nmotion 500 400\n' >"$s"
		;;
	relaunch)
		SETUP=$SEED_DOCK
		XCLIENT=none
		printf 'sleep 1500\nshell pkill -x xdockapp || true\nsleep 1000\nmotion 963 67\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\nmotion 500 400\n' >"$s"
		;;
	mapfirst)
		CLIENT="$CLIENT -m"
		printf 'sleep 1000\nmotion 500 400\n' >"$s"
		;;
	drop | dropaware)
		[ "$1" = drop ] || CLIENT="$CLIENT -d"
		{
			printf 'motion 3 707\ndown 1\nmotion 40 600\nmotion 600 300\nmotion 950 90\nmotion 963 67\nsleep 200\nup 1\nsleep 300\n'
			printf '%s\n' "shell '$T/xdndsend' 990 96 file:///tmp/one >\"\$HOME/xdnd.txt\""
			printf 'sleep 1000\nmotion 500 400\n'
		} >"$s"
		;;
	clipauto | clipauto-ws2)
		SETUP=$SEED_CLIP
		XCLIENT=none
		{
			printf 'sleep 1500\n'
			[ "$1" = clipauto ] || printf 'motion 60 3\ndown 1\nup 1\nsleep 2500\n'
			printf 'motion 500 400\n'
		} >"$s"
		;;
	*)
		echo "unknown scenario: $1" >&2
		exit 2
		;;
	esac
}

[ $# -gt 0 ] || set -- undocked noiconwin bigicon click edgeclick altclick menu quit drag clipdrag \
	docked dockmenu exited relaunch mapfirst clipauto clipauto-ws2 drop dropaware
result=0
for name in "$@"; do
	scenario "$name"
	homes=$TMP/homes-$name
	printf "sleep 1000\\nshell '%s' >\"\$HOME/xtree.txt\"\n" "$T/xtree" >>"$TMP/$name"
	st=0
	XCLIENT=$XCLIENT HOME_SETUP=$SETUP KEEP_HOMES=$homes "$ROOT/scripts/compare-input.sh" -x "dockapp-$name" 1024x768 \
		"$CLIENT" "$TMP/$name" >"$TMP/$name.log" 2>&1 || st=$?
	pixels=$(grep -o '[0-9]* differing pixels' "$TMP/$name.log" || true)
	if [ $st -eq 2 ] || [ -z "$pixels" ]; then
		cat "$TMP/$name.log" >&2
		echo "$name: error"
		result=2
		continue
	fi
	ref=$homes/ref/GNUstep/Defaults/WMState
	ours=$homes/ours/.local/state/waystep/WMState
	if [ -f "$ref" ] && [ -f "$ours" ] && cmp -s "$ref" "$ours"; then
		state="WMState identical"
	else
		state="WMState differs"
		[ $result -eq 2 ] || result=1
	fi
	if [ -n "${KEEP_STATE:-}" ]; then
		cp "$homes/ref/xtree.txt" "$ROOT/.amp/in/artifacts/cmp-dockapp-$name-ref.xtree" 2>/dev/null || true
		cp "$homes/ours/xtree.txt" "$ROOT/.amp/in/artifacts/cmp-dockapp-$name-ours.xtree" 2>/dev/null || true
	fi
	if cmp -s "$homes/ref/xtree.txt" "$homes/ours/xtree.txt"; then
		state="$state, X tree identical"
	else
		state="$state, X tree differs"
		cp "$homes/ref/xtree.txt" "$ROOT/.amp/in/artifacts/cmp-dockapp-$name-ref.xtree" 2>/dev/null || true
		cp "$homes/ours/xtree.txt" "$ROOT/.amp/in/artifacts/cmp-dockapp-$name-ours.xtree" 2>/dev/null || true
		[ $result -eq 2 ] || result=1
	fi
	if [ -f "$homes/ref/xdnd.txt" ] || [ -f "$homes/ours/xdnd.txt" ]; then
		if cmp -s "$homes/ref/xdnd.txt" "$homes/ours/xdnd.txt"; then
			state="$state, drop identical ($(cat "$homes/ref/xdnd.txt"))"
		else
			state="$state, drop differs"
			[ $result -eq 2 ] || result=1
		fi
	fi
	if [ -n "${KEEP_STATE:-}" ] || [ "$state" != "${state#WMState differs}" ]; then
		cp "$ref" "$ROOT/.amp/in/artifacts/cmp-dockapp-$name-ref.WMState" 2>/dev/null || true
		cp "$ours" "$ROOT/.amp/in/artifacts/cmp-dockapp-$name-ours.WMState" 2>/dev/null || true
	fi
	note=
	# The Dock's menu draws its submenu arrow solid, unlike Window Maker.
	if [ $st -eq 1 ] && [ "$name" = dockmenu ]; then
		st=0
		note=" (intended: solid submenu arrow)"
	fi
	[ $st -eq 0 ] || { [ $result -eq 2 ] || result=1; }
	echo "$name: $pixels, $state$note"
done
exit $result
