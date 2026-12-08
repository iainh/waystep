#!/bin/sh
# Compares real Window Maker with waystep for Dock drawers at 1024x768,
# then the WMState both sessions saved when they ended.
#
# Usage: scripts/compare-drawers.sh [SCENARIO...]
#
# The seeded Dock holds the docked solidapp at slot 1 and, unless the
# scenario says otherwise, Drawer0 at slot 2 (960,128) with appa and appb.
#
# Scenarios (all by default):
#   closed      the drawer collapsed
#   open        the drawer open
#   toggle      double-click the collapsed drawer's tile: it opens
#   add-drawer  no drawer; the Dock menu's "Add a drawer" (waystepctl
#               icons adddrawer on waystep's side, until the menus area
#               is merged)
#   move-out    drag appb out of the open drawer and drop it on the root
#   move-drawer drag the open drawer down two Dock slots
#
# Writes .amp/in/artifacts/cmp-drawers-NAME-{ref,ours,diff}.png (and with
# KEEP_STATE=1 both saved WMState files). Exits 0
# when every scenario matches, 1 otherwise, 2 on errors.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$ROOT/tools
PREFIX=$ROOT/deps/wmaker-prefix
[ -x "$T/solidapp" ] || { echo "missing tools/solidapp" >&2; exit 2; }
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/cmpdrawers.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

# seed NAME COLLAPSED|none: writes $TMP/seed-NAME.sh.
seed() {
	f=$TMP/seed-$1.sh
	drawers=
	if [ "$2" != none ]; then
		drawers="  Drawers = (
    {
      Name = Drawer0;
      Position = \"960,128\";
      Dock = {
        Applications = (
          {
            Command = \"$T/solidapp -t AppA -a appa\";
            Name = appa.appa;
            AutoLaunch = No;
            Forced = No;
            Position = \"-1,0\";
            Lock = No;
          },
          {
            Command = \"$T/solidapp -t AppB -a appb\";
            Name = appb.appb;
            AutoLaunch = No;
            Forced = No;
            Position = \"-2,0\";
            Lock = No;
          }
        );
        Collapsed = $2;
        AutoCollapse = No;
        AutoAttractIcons = No;
      };
    }
  );"
	fi
	cat >"$f" <<EOF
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
        Command = "$T/solidapp -g 300x200 -t Untitled -c ffffff -a xsolid";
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
$drawers
}
STATE
EOF
	chmod +x "$f"
}

# scenario NAME: sets STATE and writes the steps to $TMP/NAME.
scenario() {
	s=$TMP/$1
	case "$1" in
	closed)
		STATE=Yes
		printf 'motion 500 400\n' >"$s"
		;;
	open)
		STATE=No
		printf 'motion 500 400\n' >"$s"
		;;
	toggle)
		STATE=Yes
		printf 'motion 990 160\ndown 1\nup 1\ndown 1\nup 1\nsleep 300\nmotion 500 400\n' >"$s"
		;;
	add-drawer)
		STATE=none
		cat >"$s" <<'EOF'
ref "$XINPUT" motion 990 30
ref "$XINPUT" down 3
ref "$XINPUT" sleep 200
ref "$XINPUT" motion 960 62
ref "$XINPUT" sleep 200
ref "$XINPUT" up 3
ours icons adddrawer
sleep 500
motion 500 400
EOF
		;;
	move-out)
		STATE=No
		printf 'motion 862 160\ndown 1\nmotion 700 300\nmotion 500 500\nsleep 200\nup 1\nsleep 1000\nmotion 500 400\n' >"$s"
		;;
	move-drawer)
		STATE=No
		printf 'motion 990 160\ndown 1\nmotion 990 200\nmotion 990 290\nsleep 200\nup 1\nsleep 1000\nmotion 500 400\n' >"$s"
		;;
	*)
		echo "unknown scenario: $1" >&2
		exit 2
		;;
	esac
}

[ $# -gt 0 ] || set -- closed open toggle add-drawer move-out move-drawer
result=0
for name in "$@"; do
	scenario "$name"
	seed "$name" "$STATE"
	homes=$TMP/homes-$name
	st=0
	HOME_SETUP=$TMP/seed-$name.sh KEEP_HOMES=$homes "$ROOT/scripts/compare-input.sh" "drawers-$name" 1024x768 \
		"-g 300x200 -t Other -c 80c0ff" "$TMP/$name" >"$TMP/$name.log" 2>&1 || st=$?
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
		cp "$ref" "$ROOT/.amp/in/artifacts/cmp-drawers-$name-ref.WMState" 2>/dev/null || true
		cp "$ours" "$ROOT/.amp/in/artifacts/cmp-drawers-$name-ours.WMState" 2>/dev/null || true
	fi
	if [ -f "$ref" ] && [ -f "$ours" ] && cmp -s "$ref" "$ours"; then
		state="WMState identical"
	else
		state="WMState differs"
		cp "$ref" "$ROOT/.amp/in/artifacts/cmp-drawers-$name-ref.WMState" 2>/dev/null || true
		cp "$ours" "$ROOT/.amp/in/artifacts/cmp-drawers-$name-ours.WMState" 2>/dev/null || true
		[ $result -eq 2 ] || result=1
	fi
	[ $st -eq 0 ] || { [ $result -eq 2 ] || result=1; }
	echo "$name: $pixels, $state"
done
exit $result
