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
#   session     launch with SaveSessionOnExit: the saved application
#               names the Dock it was launched from
#   session-mini  the same, then miniaturize the docked application
#   session-hide  hideothers with SaveSessionOnExit: one hidden application
#   ws-rename   the Clip menu's Rename Workspace: "xy" typed, then Return
#   save-session  the root menu's Save Session without SaveSessionOnExit
#   clear-session  the root menu's Clear Session on a saved session
#   menu-dock, menu-dockicon, menu-clip, menu-appicon, menu-mini
#               the menu Button3 opens on the Dock tile, the docked
#               xsolid, the Clip, an application icon and a miniwindow,
#               captured with the button held
#   restore     a saved session whose application is in the Dock: it
#               starts from its docked icon (solidapp execs the client,
#               so the window's command differs and it is placed anew)
#   restore-x   a saved X client whose command matches: it gets the
#               saved geometry and is shaded. Window Maker leaves the
#               restored window out of the WMState it then saves and
#               waystep does not, so only the pixels are compared.
#   clip-merged  the seeded Dock with ClipMergedInDock: Control-click the
#               Dock tile's right arrow for workspace 2
#   clip-notitle  ShowClipTitle = NO, then Control-click the Clip's right
#               arrow for workspace 2
#   no-clip, no-dock  DisableClip, DisableDock with the seeded Dock
#   no-drawers  DisableDrawers: the Dock tile's menu, button held
#   wrap        the seeded Dock dragged to the bottom: WrapAppiconsInDock
#               moves the docked xsolid round to the top
#   clip-wsmenu  Button2 held on the Clip: its workspace menu, after a
#               Control-click made workspace 2
#   ws-in-use   a window on a new workspace 2, back to workspace 1,
#               then the root menu's Workspaces > Destroy Last from the
#               keyboard: the refusal dialog
#   ws-mouse-off  DisableWSMouseActions: Button3 held on the root window
#               opens no menu
#
# Writes .amp/in/artifacts/cmp-icons-NAME-{ref,ours,diff}.png and prints
# the differing pixels and whether WMState is byte-identical (apart from
# the client's name, xsolid or wlsolid, in saved commands). Exits 0 when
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

# The other scenarios get only the installed defaults, so neither side
# runs wmaker.inst.
SEED_BASE=$TMP/seed-base.sh
cat >"$SEED_BASE" <<EOF
#!/bin/sh
set -eu
mkdir -p "\$HOME/GNUstep/Defaults"
cp '$PREFIX/etc/WindowMaker/WindowMaker' "\$HOME/GNUstep/Defaults/WindowMaker"
EOF
chmod +x "$SEED_BASE"

# The seed with SaveSessionOnExit, so WMState lists the applications.
SEED_SESSION=$TMP/seed-session.sh
cat >"$SEED_SESSION" <<EOF
#!/bin/sh
set -eu
'$SEED'
sed -i 's/SaveSessionOnExit = NO;/SaveSessionOnExit = YES;/' "\$HOME/GNUstep/Defaults/WindowMaker"
EOF
chmod +x "$SEED_SESSION"

# The session seed plus a saved application that was in the Dock.
SEED_RESTORE=$TMP/seed-restore.sh
cat >"$SEED_RESTORE" <<EOF
#!/bin/sh
set -eu
'$SEED_SESSION'
sed -i '1a\  Applications = ({Name = xsolid.xsolid; Command = "$T/solidapp $LAUNCH_ARGS"; Dock = Dock; Workspace = "Workspace 1"; Geometry = "300x200+200+150"; Miniaturized = No; Hidden = No; Shaded = No; Maximized = 0x0000; ShortcutMask = 0;});' "\$HOME/GNUstep/Defaults/WMState"
EOF
chmod +x "$SEED_RESTORE"

SEED_RESTORE_X=$TMP/seed-restore-x.sh
cat >"$SEED_RESTORE_X" <<EOF
#!/bin/sh
set -eu
'$SEED_SESSION'
sed -i '1a\  Applications = ({Name = saved.saved; Command = "$T/xsolid -g 300x200 -t Saved -c ffffff -a saved"; Workspace = "Workspace 1"; Geometry = "300x200+200+150"; Miniaturized = No; Hidden = No; Shaded = Yes; Maximized = 0x0000; ShortcutMask = 0;});' "\$HOME/GNUstep/Defaults/WMState"
EOF
chmod +x "$SEED_RESTORE_X"

# A root menu with Save Session and Clear Session as its first two entries,
# without SaveSessionOnExit; for clear-session WMState also holds a saved
# session for the entry to remove.
SEED_SESSION_MENU=$TMP/seed-session-menu.sh
cat >"$SEED_SESSION_MENU" <<EOF
#!/bin/sh
set -eu
'$SEED_BASE'
printf '%s\n' '("Window Maker", ("Save Session", SAVE_SESSION), ("Clear Session", CLEAR_SESSION))' >"\$HOME/GNUstep/Defaults/WMRootMenu"
EOF
chmod +x "$SEED_SESSION_MENU"

# A root menu holding only the Workspaces menu.
SEED_WS_MENU=$TMP/seed-ws-menu.sh
cat >"$SEED_WS_MENU" <<EOF
#!/bin/sh
set -eu
'$SEED_BASE'
printf '%s\n' '("Window Maker", ("Workspaces", WORKSPACE_MENU))' >"\$HOME/GNUstep/Defaults/WMRootMenu"
EOF
chmod +x "$SEED_WS_MENU"

SEED_SAVED=$TMP/seed-saved.sh
cat >"$SEED_SAVED" <<EOF
#!/bin/sh
set -eu
'$SEED_SESSION_MENU'
printf '%s\n' '{Applications = ({Name = gone.gone; Command = true; Workspace = "Workspace 1"; Geometry = "300x200+200+150"; Miniaturized = No; Hidden = No; Shaded = No; Maximized = 0x0000; ShortcutMask = 0;}); Workspace = "Workspace 1";}' >"\$HOME/GNUstep/Defaults/WMState"
EOF
chmod +x "$SEED_SAVED"

# scenario NAME: sets CLIENT, SEEDED and writes the steps to $TMP/NAME.
scenario() {
	SEEDED=
	DEFAULTS=
	XMODE=
	STATE_CHECK=1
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
	session|session-mini)
		SEEDED=session
		CLIENT="-g 300x200 -t Other -c 80c0ff -a other"
		{
			printf 'motion 990 96\ndown 1\nup 1\ndown 1\nup 1\nsleep 1500\n'
			# The launched window's miniaturize button.
			[ "$1" = session ] || printf 'motion %s\ndown 1\nup 1\nsleep 500\n' "${SESSION_MINI_AT:-74 10}"
			printf 'motion 500 400\n'
		} >"$s"
		;;
	save-session|clear-session)
		# The root menu opened at (150, 600), below the window: Save
		# Session at y=637, Clear Session at 660.
		SEEDED=session-menu
		at=637
		[ "$1" = save-session ] || { SEEDED=saved; at=660; }
		CLIENT="-g 300x200 -t Other -c 80c0ff -a other"
		printf 'motion 150 600\ndown 3\nsleep 400\nmotion 150 %s\nsleep 300\nup 3\nsleep 500\nmotion 500 400\n' "$at" >"$s"
		;;
	restore-x)
		# Both sides run X clients (waystep through XWayland).
		SEEDED=restore-x
		XMODE=-x
		STATE_CHECK=
		CLIENT="-g 200x150 -t Other -c 80c0ff -a other"
		printf 'sleep 1500\nmotion 500 400\n' >"$s"
		;;
	restore)
		SEEDED=restore
		CLIENT="-g 200x150 -t Other -c 80c0ff -a other"
		printf 'sleep 1500\nmotion 500 400\n' >"$s"
		;;
	menu-dock | menu-dockicon | menu-clip)
		SEEDED=1
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		case "$1" in
		menu-dock) at="990 30" ;;
		menu-dockicon) at="990 96" ;;
		menu-clip) at="32 32" ;;
		esac
		printf 'motion %s\ndown 3\nsleep 500\n' "$at" >"$s"
		;;
	menu-appicon | menu-mini)
		[ "$1" = menu-mini ] || CLIENT="$CLIENT -a xsolid"
		printf 'motion 370 266\ndown 1\nup 1\nsleep 500\nmotion 32 736\ndown 3\nsleep 500\n' >"$s"
		;;
	session-hide)
		SEEDED=session
		CLIENT="-t First -c ffffff -a appa"
		printf "client -g 200x150 -t Second -c 80c0ff -a appb\nmotion 32 736\nkeydown Alt_L\ndown 1\nup 1\ndown 1\nup 1\nkeyup Alt_L\nmotion 500 400\nsleep 500\n" >"$s"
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
	ws-rename)
		printf 'motion 32 32\ndown 3\nsleep 400\nmotion 60 69\nsleep 300\nup 3\nsleep 800\nkey x\nkey y\nkey Return\nsleep 500\nmotion 500 400\n' >"$s"
		;;
	twoapps)
		CLIENT="-t First -c ffffff -a appa"
		printf "client -g 200x150 -t Second -c 80c0ff -a appb\nmotion 500 400\n" >"$s"
		;;
	hideothers)
		CLIENT="-t First -c ffffff -a appa"
		printf "client -g 200x150 -t Second -c 80c0ff -a appb\nmotion 32 736\nkeydown Alt_L\ndown 1\nup 1\ndown 1\nup 1\nkeyup Alt_L\nmotion 500 400\nsleep 500\n" >"$s"
		;;
	clip-merged)
		SEEDED=1
		DEFAULTS="ClipMergedInDock YES"
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		printf 'motion 1020 3\nkeydown Control_L\ndown 1\nup 1\nkeyup Control_L\nsleep 2500\nmotion 500 400\n' >"$s"
		;;
	clip-notitle)
		DEFAULTS="ShowClipTitle NO"
		printf 'motion 60 3\nkeydown Control_L\ndown 1\nup 1\nkeyup Control_L\nsleep 2500\nmotion 500 400\n' >"$s"
		;;
	no-clip | no-dock)
		SEEDED=1
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		case "$1" in
		no-clip) DEFAULTS="DisableClip YES" ;;
		no-dock) DEFAULTS="DisableDock YES" ;;
		esac
		printf 'motion 500 400\n' >"$s"
		;;
	no-drawers)
		SEEDED=1
		DEFAULTS="DisableDrawers YES"
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		printf 'motion 990 30\ndown 3\nsleep 500\n' >"$s"
		;;
	wrap)
		SEEDED=1
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		printf 'motion 990 30\ndown 1\nmotion 990 200\nmotion 990 400\nmotion 990 600\nmotion 990 760\nmotion 990 765\nup 1\nsleep 500\nmotion 500 400\n' >"$s"
		;;
	clip-wsmenu)
		printf 'motion 60 3\nkeydown Control_L\ndown 1\nup 1\nkeyup Control_L\nsleep 2500\nmotion 32 32\ndown 2\nsleep 500\n' >"$s"
		;;
	ws-in-use)
		SEEDED=ws-menu
		{
			printf 'motion 60 3\nkeydown Control_L\ndown 1\nup 1\nkeyup Control_L\nsleep 2500\n'
			printf "client -g 200x150 -t Second -c 80c0ff\n"
			printf 'motion 3 60\ndown 1\nup 1\nsleep 2500\n'
			printf 'motion 150 600\nkey F12\nsleep 400\nkey Down\nsleep 300\nkey Right\nsleep 300\nkey Down\nsleep 300\nkey Return\nsleep 800\n'
		} >"$s"
		;;
	ws-mouse-off)
		DEFAULTS="DisableWSMouseActions YES"
		printf 'motion 500 500\ndown 3\nsleep 500\n' >"$s"
		;;
	*)
		echo "unknown scenario: $1" >&2
		exit 2
		;;
	esac
}

[ $# -gt 0 ] || set -- mini appmini dock launch twoapps hideothers settings-edit ws-mini ws-back ws-rename \
	session session-mini session-hide save-session clear-session restore restore-x \
	menu-dock menu-dockicon menu-clip menu-appicon menu-mini \
	clip-merged clip-notitle no-clip no-dock no-drawers wrap clip-wsmenu ws-in-use ws-mouse-off
result=0
for name in "$@"; do
	scenario "$name"
	homes=$TMP/homes-$name
	setup=$SEED_BASE
	case "$SEEDED" in
	1) setup=$SEED ;;
	session) setup=$SEED_SESSION ;;
	session-menu) setup=$SEED_SESSION_MENU ;;
	saved) setup=$SEED_SAVED ;;
	ws-menu) setup=$SEED_WS_MENU ;;
	restore) setup=$SEED_RESTORE ;;
	restore-x) setup=$SEED_RESTORE_X ;;
	esac
	if [ -n "$DEFAULTS" ]; then
		{
			echo '#!/bin/sh'
			echo 'set -eu'
			echo "'$setup'"
			printf '%s\n' "$DEFAULTS" | while read -r key value; do
				echo "'$PREFIX/bin/wdwrite' WindowMaker '$key' '$value'"
			done
		} >"$TMP/seed-$name.sh"
		chmod +x "$TMP/seed-$name.sh"
		setup=$TMP/seed-$name.sh
	fi
	st=0
	HOME_SETUP=$setup KEEP_HOMES=$homes "$ROOT/scripts/compare-input.sh" $XMODE "icons-$name" 1024x768 \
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
	# Saved commands name the client each side ran (xsolid or wlsolid).
	if [ -f "$ref" ] && [ -f "$ours" ] &&
		sed 's|/tools/[xw]l*solid |/tools/solid |' "$ref" >"$TMP/ref.WMState" &&
		sed 's|/tools/[xw]l*solid |/tools/solid |' "$ours" >"$TMP/ours.WMState" &&
		cmp -s "$TMP/ref.WMState" "$TMP/ours.WMState"; then
		state="WMState identical"
	elif [ -z "$STATE_CHECK" ]; then
		state="WMState not compared"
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
