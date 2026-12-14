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
#   settings-panel  the docked xsolid's Docked Application Settings panel
#   settings-edit  the same panel: Start, Lock and a middle-click
#               command, then OK; settings-typed captures it before OK
#   session     launch with SaveSessionOnExit: the saved application
#               names the Dock it was launched from
#   session-mini  the same, then miniaturize the docked application
#   session-hide  hideothers with SaveSessionOnExit: one hidden application
#   ws-rename   the Clip menu's Rename Workspace: "xy" typed, then Return
#   save-session  the root menu's Save Session without SaveSessionOnExit
#   clear-session  the root menu's Clear Session on a saved session
#   balloon-dock, balloon-clip  AppIconBalloons over the docked xsolid
#               and over the Clip
#   balloon-appicon, balloon-mini, balloon-preview, balloon-next
#               an application icon's balloon, a miniwindow's title and
#               its preview balloon, and the miniwindow's balloon shown
#               at once after the icon's
#   dock-x      an X client's icon dropped on the Dock: without
#               WM_COMMAND it is docked with its process's command line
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
#   net-icon, net-margin, net-big, net-user, net-always, hints-icon,
#   hints-mask, hints-bitmap, net-change  X clients' own icons
#   wl-icon, wl-margin, wl-desktop  a Wayland client's xdg-toplevel-icon
#               and its desktop entry's icon, against _NET_WM_ICON
#   cache-dock, cache-remove, cache-load  the icon cache
#   drop-dock   XDND: files dropped on the docked xsolid run its
#               DropCommand with them for %d
#   drop-refused  drops on the Dock and Clip tiles, which refuse them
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
d=\$WM_CONFIG
mkdir -p "\$d" "\$WM_STATE"
cp '$PREFIX/etc/WindowMaker/WindowMaker' "\$d/WindowMaker"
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
mkdir -p "\$WM_CONFIG" "\$WM_STATE"
cp '$PREFIX/etc/WindowMaker/WindowMaker' "\$WM_CONFIG/WindowMaker"
EOF
chmod +x "$SEED_BASE"

# The seed with SaveSessionOnExit, so WMState lists the applications.
SEED_SESSION=$TMP/seed-session.sh
cat >"$SEED_SESSION" <<EOF
#!/bin/sh
set -eu
'$SEED'
sed -i 's/SaveSessionOnExit = NO;/SaveSessionOnExit = YES;/' "\$WM_CONFIG/WindowMaker"
EOF
chmod +x "$SEED_SESSION"

# The session seed plus a saved application that was in the Dock.
SEED_RESTORE=$TMP/seed-restore.sh
cat >"$SEED_RESTORE" <<EOF
#!/bin/sh
set -eu
'$SEED_SESSION'
sed -i '1a\  Applications = ({Name = xsolid.xsolid; Command = "$T/solidapp $LAUNCH_ARGS"; Dock = Dock; Workspace = "Workspace 1"; Geometry = "300x200+200+150"; Miniaturized = No; Hidden = No; Shaded = No; Maximized = 0x0000; ShortcutMask = 0;});' "\$WM_STATE/WMState"
EOF
chmod +x "$SEED_RESTORE"

SEED_RESTORE_X=$TMP/seed-restore-x.sh
cat >"$SEED_RESTORE_X" <<EOF
#!/bin/sh
set -eu
'$SEED_SESSION'
sed -i '1a\  Applications = ({Name = saved.saved; Command = "$T/xsolid -g 300x200 -t Saved -c ffffff -a saved"; Workspace = "Workspace 1"; Geometry = "300x200+200+150"; Miniaturized = No; Hidden = No; Shaded = Yes; Maximized = 0x0000; ShortcutMask = 0;});' "\$WM_STATE/WMState"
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
printf '%s\n' '("Window Maker", ("Save Session", SAVE_SESSION), ("Clear Session", CLEAR_SESSION))' >"\$WM_CONFIG/WMRootMenu"
EOF
chmod +x "$SEED_SESSION_MENU"

# A root menu holding only the Workspaces menu.
SEED_WS_MENU=$TMP/seed-ws-menu.sh
cat >"$SEED_WS_MENU" <<EOF
#!/bin/sh
set -eu
'$SEED_BASE'
printf '%s\n' '("Window Maker", ("Workspaces", WORKSPACE_MENU))' >"\$WM_CONFIG/WMRootMenu"
EOF
chmod +x "$SEED_WS_MENU"

SEED_SAVED=$TMP/seed-saved.sh
cat >"$SEED_SAVED" <<EOF
#!/bin/sh
set -eu
'$SEED_SESSION_MENU'
printf '%s\n' '{Applications = ({Name = gone.gone; Command = true; Workspace = "Workspace 1"; Geometry = "300x200+200+150"; Miniaturized = No; Hidden = No; Shaded = No; Maximized = 0x0000; ShortcutMask = 0;}); Workspace = "Workspace 1";}' >"\$WM_STATE/WMState"
EOF
chmod +x "$SEED_SAVED"

# The seed plus WMWindowAttributes from $ATTRS (written per scenario).
SEED_ATTRS=$TMP/seed-attrs.sh
cat >"$SEED_ATTRS" <<EOF
#!/bin/sh
set -eu
'$SEED'
cp '$TMP/attrs' "\$WM_CONFIG/WMWindowAttributes"
# An icon in the icon cache, for the attributes to name.
c=\$WM_CACHE
mkdir -p "\$c"
cp '$ROOT/scripts/testdata/cached-icon.xpm' "\$c/xsolid.xsolid.xpm"
EOF
chmod +x "$SEED_ATTRS"
SEED_BASE_ATTRS=$TMP/seed-base-attrs.sh
cat >"$SEED_BASE_ATTRS" <<EOF
#!/bin/sh
set -eu
'$SEED_BASE'
cp '$TMP/attrs' "\$WM_CONFIG/WMWindowAttributes"
EOF
chmod +x "$SEED_BASE_ATTRS"

# The seed with a DropCommand for the docked xsolid: dropped.sh writes its
# arguments to ~/drop.txt, one per line, and starts xsolid titled with
# the first.
DROPPED=$TMP/dropped.sh
cat >"$DROPPED" <<EOF
#!/bin/sh
set -eu
printf '%s\n' "\$@" >"\$HOME/drop.txt"
exec '$T/solidapp' -g 300x200 -c ffffff -a xsolid -t "\$1"
EOF
chmod +x "$DROPPED"
SEED_DROP=$TMP/seed-drop.sh
cat >"$SEED_DROP" <<EOF
#!/bin/sh
set -eu
'$SEED'
s=\$WM_STATE/WMState
sed 's|^        Name = xsolid.xsolid;|        DropCommand = "$DROPPED %d";\n&|' "\$s" >"\$s.new"
mv "\$s.new" "\$s"
EOF
chmod +x "$SEED_DROP"

# A desktop entry for the app_id xsolid whose hicolor icon is xsolid -I
# 48's pattern, for wlsolid -A on waystep's side.
SEED_DESKTOP=$TMP/seed-desktop.sh
cat >"$SEED_DESKTOP" <<EOF
#!/bin/sh
set -eu
'$SEED_BASE'
d=\$HOME/.local/share
mkdir -p "\$d/applications" "\$d/icons/hicolor/48x48/apps"
printf '[Desktop Entry]\nType=Application\nName=xsolid\nIcon=waystep-pattern\n' >"\$d/applications/xsolid.desktop"
cp '$ROOT/scripts/testdata/icon-pattern-48.png' "\$d/icons/hicolor/48x48/apps/waystep-pattern.png"
EOF
chmod +x "$SEED_DESKTOP"

# X clients with icons of their own (tools/xsolid -I, -X and -Y): the same
# pattern on both sides.
MINI_STEPS='motion 370 266\ndown 1\nup 1\nsleep 500\nmotion 500 400\n'

# scenario NAME: sets CLIENT, SEEDED, PREFS (KEY VALUE pairs written with
# wdwrite after the seed), ATTRS (WMWindowAttributes, for SEEDED=attrs or
# base-attrs) and writes the steps to $TMP/NAME.
scenario() {
	SEEDED=
	PREFS=
	ATTRS=
	XMODE=
	MASK=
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
	settings-panel)
		# The docked xsolid's "Settings..." (the Dock icon menu's sixth
		# entry), opened with the button held over it and released.
		SEEDED=1
		# "Start when WayStep is started" names WayStep where Window
		# Maker names itself.
		MASK=545,180,215,17
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		printf 'motion 990 96\ndown 3\nsleep 200\nmotion 960 225\nsleep 200\nup 3\nsleep 800\n' >"$s"
		;;
	settings-edit | settings-typed)
		# The Dock icon's "Settings..." panel, as settings-panel opens it:
		# "xy" typed as the middle-click command, Start and Lock switched
		# on, then OK. The panel's frame is at (512, 64) beside the Dock and
		# its contents start 26 px lower; the points are the centres of the
		# middle-click field, the two switches and OK in its layout.
		SEEDED=1
		[ "$1" = settings-edit ] || MASK=545,180,215,17
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		{
			printf 'motion 990 96\ndown 3\nsleep 200\nmotion 960 225\nsleep 200\nup 3\nsleep 800\n'
			printf 'motion 645 327\ndown 1\nup 1\nkey x\nkey y\n'
			printf 'motion 530 187\ndown 1\nup 1\nmotion 530 212\ndown 1\nup 1\n'
			if [ "$1" = settings-typed ]; then
				# Before OK, the field focused and its cursor shown.
				printf 'motion 645 327\nsleep 200\n'
			else
				printf 'motion 740 543\ndown 1\nup 1\nsleep 500\nmotion 500 400\n'
			fi
		} >"$s"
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
	dock-x)
		# An X client that sets no WM_COMMAND: its icon dragged to the
		# Dock's third slot is docked with its process's command line, so
		# no "Dock Icon" dialog asks for one.
		SEEDED=1
		XMODE=-x
		CLIENT="-g 300x200 -t Other -c 80c0ff -a other"
		printf 'motion 32 736\ndown 1\nmotion 60 700\nmotion 400 400\nmotion 980 150\nmotion 990 160\nsleep 300\nup 1\nsleep 1500\nmotion 500 400\n' >"$s"
		;;
	balloon-dock | balloon-clip)
		# AppIconBalloons: the docked xsolid's command, the Clip's
		# workspace name (longer than five characters).
		SEEDED=1
		PREFS="AppIconBalloons YES"
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		at="990 96"
		[ "$1" = balloon-dock ] || at="20 40"
		printf 'motion %s\nsleep 1500\n' "$at" >"$s"
		;;
	balloon-appicon | balloon-mini | balloon-preview | balloon-next)
		# An X application's icon and a miniwindow (both sides run xsolid,
		# so the commands match): their balloons after the delay, and for
		# balloon-next the miniwindow's at once after the icon's.
		XMODE=-x
		CLIENT="-g 300x200 -t Untitled -c ffffff -a xsolid"
		case "$1" in
		balloon-appicon) PREFS="AppIconBalloons YES" ;;
		balloon-mini) PREFS="MiniwindowTitleBalloons YES" ;;
		balloon-preview) PREFS="MiniwindowPreviewBalloons YES MiniwindowTitleBalloons YES MiniPreviewSize 100" ;;
		balloon-next) PREFS="AppIconBalloons YES MiniwindowTitleBalloons YES" ;;
		esac
		{
			[ "$1" = balloon-appicon ] || printf 'client -g 200x150 -t Mini -c 80c0ff\nkeydown Alt_L\nkey m\nkeyup Alt_L\nsleep 1000\n'
			case "$1" in
			balloon-appicon) printf 'motion 32 736\nsleep 1500\n' ;;
			balloon-next) printf 'motion 32 736\nsleep 1500\nmotion 96 736\nsleep 200\n' ;;
			*) printf 'motion 96 736\nsleep 1500\n' ;;
			esac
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
	clip-merged)
		SEEDED=1
		PREFS="ClipMergedInDock YES"
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		printf 'motion 1020 3\nkeydown Control_L\ndown 1\nup 1\nkeyup Control_L\nsleep 2500\nmotion 500 400\n' >"$s"
		;;
	clip-notitle)
		PREFS="ShowClipTitle NO"
		printf 'motion 60 3\nkeydown Control_L\ndown 1\nup 1\nkeyup Control_L\nsleep 2500\nmotion 500 400\n' >"$s"
		;;
	no-clip | no-dock)
		SEEDED=1
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		case "$1" in
		no-clip) PREFS="DisableClip YES" ;;
		no-dock) PREFS="DisableDock YES" ;;
		esac
		printf 'motion 500 400\n' >"$s"
		;;
	no-drawers)
		SEEDED=1
		PREFS="DisableDrawers YES"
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
		PREFS="DisableWSMouseActions YES"
		printf 'motion 500 500\ndown 3\nsleep 500\n' >"$s"
		;;
	net-icon | net-margin | net-big | net-user | net-always | hints-icon | hints-mask | hints-bitmap)
		# An X client's own icon on its application icon and miniwindow:
		# _NET_WM_ICON (with and without EnforceIconMargin, one to scale
		# down), WMWindowAttributes' Icon losing to it and winning with
		# AlwaysUserIcon, and a WM_HINTS icon pixmap with and without a
		# mask and of depth 1.
		XMODE=-x
		CLIENT="-g 300x200 -t Untitled -c ffffff -a xsolid"
		case "$1" in
		net-icon) CLIENT="$CLIENT -I 16,32,48,64,70x40" ;;
		net-margin) CLIENT="$CLIENT -I 16,32,48,64,70x40"; PREFS="EnforceIconMargin YES" ;;
		net-big) CLIENT="$CLIENT -I 100x80"; PREFS="EnforceIconMargin YES" ;;
		net-user | net-always)
			CLIENT="$CLIENT -I 32"
			SEEDED=base-attrs
			ATTRS='{ xsolid = { Icon = Terminal.xpm; }; }'
			[ "$1" = net-user ] || ATTRS='{ xsolid = { Icon = Terminal.xpm; AlwaysUserIcon = Yes; }; }'
			;;
		hints-icon) CLIENT="$CLIENT -X 90x70" ;;
		hints-mask) CLIENT="$CLIENT -X 40x30" ;;
		hints-bitmap) CLIENT="$CLIENT -Y 24x20" ;;
		esac
		printf "$MINI_STEPS" >"$s"
		;;
	wl-icon | wl-margin | wl-desktop)
		# A Wayland client's icon against the same pattern in _NET_WM_ICON:
		# xdg-toplevel-icon-v1 buffers (without and with EnforceIconMargin),
		# and the hicolor icon of the app_id's desktop entry.
		CLIENT="-g 300x200 -t Untitled -c ffffff -a xsolid -I 16,32,48,64"
		case "$1" in
		wl-margin) PREFS="EnforceIconMargin YES" ;;
		wl-desktop)
			CLIENT="-g 300x200 -t Untitled -c ffffff -a xsolid -I 48 -A"
			SEEDED=desktop
			;;
		esac
		printf "$MINI_STEPS" >"$s"
		;;
	net-change)
		# The client replaces its _NET_WM_ICON while miniaturized.
		XMODE=-x
		CLIENT="-g 300x200 -t Untitled -c ffffff -a xsolid -I 32 -J 3500"
		printf 'motion 370 266\ndown 1\nup 1\nsleep 3000\nmotion 500 400\n' >"$s"
		;;
	cache-dock | cache-remove)
		# The icon cache: an X application with _NET_WM_ICON (named "cached",
		# not the seeded xsolid) dragged into the Dock's third slot saves
		# CachedPixmaps/cached.cached.xpm and names it in WMWindowAttributes.
		# cache-remove then drags the docked xsolid out of the Dock: its
		# icon was loaded from the cache, whose file is deleted.
		SEEDED=1
		XMODE=-x
		CLIENT="-g 300x200 -t Other -c 80c0ff -a cached -I 32"
		[ "$1" = cache-dock ] || { SEEDED=attrs; ATTRS='{ xsolid.xsolid = { Icon = xsolid.xsolid.xpm; }; }'; }
		{
			printf 'motion 32 736\ndown 1\nmotion 60 700\nmotion 400 400\nmotion 980 150\nmotion 990 160\nsleep 300\nup 1\nsleep 1500\n'
			[ "$1" = cache-dock ] || printf 'motion 990 96\ndown 1\nmotion 900 300\nmotion 500 500\nmotion 400 500\nsleep 300\nup 1\nsleep 1000\n'
			printf 'motion 500 400\n'
		} >"$s"
		;;
	cache-load)
		# A docked application whose cached icon WMWindowAttributes names:
		# the Dock shows it before the application runs.
		SEEDED=attrs
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		ATTRS='{ xsolid.xsolid = { Icon = xsolid.xsolid.xpm; }; }'
		printf 'motion 500 400\n' >"$s"
		;;
	drop-dock)
		# XDND: tools/xdndsend drops a web address and two files (one
		# percent-encoded) on the docked xsolid, whose DropCommand gets the
		# file names for %d. ~/xdnd.txt has how the drop ended.
		SEEDED=drop
		XMODE=-x
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		{
			printf '%s\n' "shell '$T/xdndsend' 990 96 http://example.com/ 'file:///tmp/drop%20me' file:///tmp/two >\"\$HOME/xdnd.txt\""
			printf 'sleep 2500\nmotion 500 400\n'
		} >"$s"
		;;
	drop-refused)
		# Drops the Dock and Clip tiles refuse: they have no DropCommand.
		SEEDED=drop
		XMODE=-x
		CLIENT="-g 300x200 -t Other -c 80c0ff"
		{
			printf '%s\n' "shell '$T/xdndsend' 990 32 file:///tmp/one >\"\$HOME/xdnd.txt\""
			printf '%s\n' "shell '$T/xdndsend' 32 32 file:///tmp/one >>\"\$HOME/xdnd.txt\""
			printf 'sleep 1000\nmotion 500 400\n'
		} >"$s"
		;;
	*)
		echo "unknown scenario: $1" >&2
		exit 2
		;;
	esac
}

[ $# -gt 0 ] || set -- mini appmini dock launch twoapps hideothers settings-panel settings-edit settings-typed ws-mini ws-back ws-rename \
	session session-mini session-hide save-session clear-session restore restore-x \
	menu-dock menu-dockicon menu-clip menu-appicon menu-mini dock-x \
	balloon-dock balloon-clip balloon-appicon balloon-mini balloon-preview balloon-next \
	clip-merged clip-notitle no-clip no-dock no-drawers wrap clip-wsmenu ws-in-use ws-mouse-off \
	net-icon net-margin net-big net-user net-always hints-icon hints-mask hints-bitmap net-change \
	wl-icon wl-margin wl-desktop cache-dock cache-remove cache-load drop-dock drop-refused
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
	attrs) setup=$SEED_ATTRS ;;
	base-attrs) setup=$SEED_BASE_ATTRS ;;
	drop) setup=$SEED_DROP ;;
	desktop) setup=$SEED_DESKTOP ;;
	esac
	printf '%s\n' "$ATTRS" >"$TMP/attrs"
	# WayStep enforces icon margins by default and Window Maker does not:
	# both sides start without them, and the margin scenarios turn them on.
	{
		echo '#!/bin/sh'
		echo 'set -eu'
		echo "'$setup'"
		set -- EnforceIconMargin NO $PREFS
		while [ $# -ge 2 ]; do
			echo "\"\$WM_WDWRITE\" WindowMaker $1 '$2'"
			shift 2
		done
	} >"$TMP/setup-$name"
	chmod +x "$TMP/setup-$name"
	setup=$TMP/setup-$name
	st=0
	MASK=$MASK HOME_SETUP=$setup KEEP_HOMES=$homes "$ROOT/scripts/compare-input.sh" $XMODE "icons-$name" 1024x768 \
		"$CLIENT" "$TMP/$name" >"$TMP/$name.log" 2>&1 || st=$?
	pixels=$(grep -o '[0-9]* differing pixels' "$TMP/$name.log" || true)
	if [ $st -eq 2 ] || [ -z "$pixels" ]; then
		cat "$TMP/$name.log" >&2
		echo "$name: error"
		result=2
		continue
	fi
	ref=$homes/ref/GNUstep/Defaults/WMState
	ours=$homes/ours/.local/state/waystep/State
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
	# The icon cache and the WMWindowAttributes that names its files.
	# The reference keeps them under ~/GNUstep, waystep in its XDG directories.
	# Window Maker caches icons as NAME.xpm and waystep as NAME.png: such a
	# pair is an intended difference, and the reference's attributes are
	# compared with the .png name.
	refcache=$homes/ref/GNUstep/Library/WindowMaker/CachedPixmaps
	ourcache=$homes/ours/.cache/waystep/CachedPixmaps
	renames= note_png=
	for r in "$refcache"/*.xpm; do
		[ -f "$r" ] || continue
		n=$(basename "$r" .xpm)
		[ ! -f "$ourcache/$n.xpm" ] && [ -f "$ourcache/$n.png" ] || continue
		renames="$renames s|$n\\.xpm|$n.png|g;"
		note_png=" (intended: the icon cache writes PNG)"
	done
	for f in WMWindowAttributes $(cd "$homes/ref/GNUstep/Library/WindowMaker" 2>/dev/null && ls CachedPixmaps/* 2>/dev/null) \
		$(cd "$homes/ours/.cache/waystep" 2>/dev/null && ls CachedPixmaps/* 2>/dev/null); do
		case $f in
		CachedPixmaps/*) r=$homes/ref/GNUstep/Library/WindowMaker/$f o=$homes/ours/.cache/waystep/$f ;;
		*) r=$homes/ref/GNUstep/Defaults/$f o=$homes/ours/.config/waystep/WindowAttributes ;;
		esac
		[ -f "$r" ] || [ -f "$o" ] || continue
		case $f in
		CachedPixmaps/*.xpm | CachedPixmaps/*.png)
			n=$(basename "$f"); n=${n%.*}
			case "$renames" in *"s|$n\\.xpm|"*) continue ;; esac
			;;
		WMWindowAttributes)
			if [ -n "$renames" ] && [ -f "$r" ]; then
				sed "$renames" "$r" >"$TMP/ref.WMWindowAttributes"
				r=$TMP/ref.WMWindowAttributes
			fi
			;;
		esac
		if ! cmp -s "$r" "$o"; then
			state="$state, $(basename "$f") differs"
			cp "$r" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ref.$(basename "$f")" 2>/dev/null || true
			cp "$o" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ours.$(basename "$f")" 2>/dev/null || true
			[ $result -eq 2 ] || result=1
		fi
	done
	# XDND: how each drop ended, and what the DropCommand got.
	for f in xdnd.txt drop.txt; do
		[ -f "$homes/ref/$f" ] || [ -f "$homes/ours/$f" ] || continue
		if [ -n "${KEEP_STATE:-}" ]; then
			cp "$homes/ref/$f" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ref.$f" 2>/dev/null || true
			cp "$homes/ours/$f" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ours.$f" 2>/dev/null || true
		fi
		if cmp -s "$homes/ref/$f" "$homes/ours/$f"; then
			state="$state, $f identical"
		else
			state="$state, $f differs"
			cp "$homes/ref/$f" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ref.$f" 2>/dev/null || true
			cp "$homes/ours/$f" "$ROOT/.amp/in/artifacts/cmp-icons-$name-ours.$f" 2>/dev/null || true
			[ $result -eq 2 ] || result=1
		fi
	done
	note=
	# Menus draw their submenu arrows solid, and panels have the
	# toolkit's Haiku-style look, unlike Window Maker.
	if [ $st -eq 1 ]; then
		case $name in
		menu-* | no-drawers) st=0 note=" (intended: solid submenu arrow)" ;;
		ws-in-use) st=0 note=" (intended: the toolkit's Haiku-style look)" ;;
		esac
	fi
	[ $st -eq 0 ] || { [ $result -eq 2 ] || result=1; }
	echo "$name: $pixels, $state$note_png$note"
done
exit $result
