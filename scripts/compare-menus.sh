#!/bin/sh
# Compares Window Maker's menus with waystep's: the root menu and its
# submenus, tearing off, scrolling, keyboard navigation, the window list
# and the window menu, each a step file in scripts/scenarios/menus run by
# scripts/compare-input.sh at 1024x768 with one 300x200 window.
#
# Usage: scripts/compare-menus.sh [SCENARIO...]   (default: all of them)
#
# The reference generates ~/GNUstep/Defaults/WMRootMenu with wmgenmenu on
# its first start, so the script starts it once, keeps that file and gives
# it to both sides of every scenario, with the WindowMaker defaults that
# first start copied so neither side runs wmaker.inst again. Prints each scenario's differing
# pixel count; the captures are .amp/in/artifacts/cmp-menu-NAME-*.png.
# Exits 0 when every scenario is identical or differs on purpose.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIR=$ROOT/scripts/scenarios/menus
CLIENT='-g 300x200 -t Untitled -c ffffff'

if [ $# -eq 0 ]; then
	set --
	for f in "$DIR"/*.txt; do
		n=$(basename "$f" .txt)
		set -- "$@" "$n"
	done
fi
for n in "$@"; do
	[ -f "$DIR/$n.txt" ] || { echo "no scenario $n" >&2; exit 2; }
done

mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/cmpmenus.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

# The reference's generated WMRootMenu and installed defaults.
REF_KEEP_HOME=$TMP/refhome "$ROOT/scripts/ref-capture.sh" "$TMP/first.png" 1024 768
cp "$TMP/refhome/GNUstep/Defaults/WMRootMenu" "$TMP/WMRootMenu"
cp "$TMP/refhome/GNUstep/Defaults/WindowMaker" "$TMP/WindowMaker"
{
	echo '#!/bin/sh'
	echo 'set -eu'
	echo 'mkdir -p "$WM_CONFIG" "$WM_STATE"'
	echo "cp '$TMP/WMRootMenu' \"\$WM_CONFIG/WMRootMenu\""
	echo "cp '$TMP/WindowMaker' \"\$WM_CONFIG/WindowMaker\""
} >"$TMP/seed"
chmod +x "$TMP/seed"

# Scenarios that differ from Window Maker on purpose: WayStep draws a
# submenu's arrow solid, and its Run dialog has the toolkit's Haiku-style
# look. They report their differing pixels but do not fail.
INTENDED="exit-dialog f12 root-apps root-workspaces root run-dialog scroll-back scroll tearoff themes window-menu-edge window-menu-sub window-menu window-shortcut-entry window-shortcuts ws-rename-dialog ws-rename"

failed=0
for n in "$@"; do
	status=0
	out=$(HOME_SETUP=$TMP/seed "$ROOT/scripts/compare-input.sh" "menu-$n" 1024x768 "$CLIENT" "$DIR/$n.txt" 2>&1) || status=$?
	note=
	case " $INTENDED " in
	*" $n "*) [ $status -ne 1 ] || { status=0; note=" (intended: solid submenu arrows and the Haiku-style look)"; } ;;
	esac
	echo "$n: $(echo "$out" | grep -E "differing|identical|error|failed" | head -n 1)$note"
	[ $status -eq 0 ] || failed=1
done
exit "$failed"
