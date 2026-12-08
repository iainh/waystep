#!/bin/sh
# Compares real Window Maker with waystep for X clients run through
# waystep's XWayland: placement, hints, decorations and clicks.
#
# Usage: scripts/x11-parity.sh [FILTER]
#
# Runs every scenario whose name contains FILTER (all by default) with
# scripts/compare.sh -x or scripts/compare-input.sh -x, prints each one's
# differing pixel count, and exits 1 if any scenario differs.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
S=$ROOT/scripts
FILTER=${1:-}
FAILED=0

mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/x11parity.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

# attributes DESC: a HOME_SETUP executable that installs
# scripts/testdata/DESC.WMWindowAttributes (after the global WindowMaker
# domain, so the reference's wmaker.inst leaves it alone).
attributes() {
	f=$TMP/$1.sh
	{
		echo '#!/bin/sh'
		echo 'set -eu'
		echo 'd=$HOME/GNUstep/Defaults'
		echo 'mkdir -p "$d"'
		echo "cp '$ROOT/deps/wmaker-prefix/etc/WindowMaker/WindowMaker' \"\$d/WindowMaker\""
		echo "cp '$S/testdata/$1.WMWindowAttributes' \"\$d/WMWindowAttributes\""
	} >"$f"
	chmod +x "$f"
	echo "$f"
}

# still NAME WxH ARGS..., with compare.sh's environment in $ENV (VAR=VALUE
# words).
ENV=
still() {
	name=$1
	shift
	case "$name" in *"$FILTER"*) ;; *) return 0 ;; esac
	out=$(env $ENV "$S/compare.sh" -x "$name" "$@" 2>&1) && st=0 || st=$?
	printf '%-24s %s\n' "$name" "$(printf '%s\n' "$out" | grep 'differing pixels' | tail -n 1)"
	[ "$st" -eq 0 ] || { FAILED=1; [ "$st" -eq 1 ] || printf '%s\n' "$out" | tail -n 5; }
}

# input NAME WxH 'CLIENT ARGS' 'STEP; STEP...' (compare-input.sh's steps)
input() {
	name=$1
	case "$name" in *"$FILTER"*) ;; *) return 0 ;; esac
	out=$(printf '%s\n' "$4" | tr ';' '\n' | "$S/compare-input.sh" -x "$1" "$2" "$3" - 2>&1) && st=0 || st=$?
	printf '%-24s %s\n' "$name" "$(printf '%s\n' "$out" | grep 'differing pixels' | tail -n 1)"
	[ "$st" -eq 0 ] || { FAILED=1; [ "$st" -eq 1 ] || printf '%s\n' "$out" | tail -n 5; }
}

still x-placed 1024x768 -g 300x200
still x-uspos 1024x768 -g 300x200+100+50
still x-ppos 1024x768 -g 300x200+400+300 -P
still x-uspos-two 800x600 -g 300x200+50+60 -n 2
still x-two 800x600 -n 2
still x-transient 1024x768 -g 400x300 -T 200x100
still x-nodelete 1024x768 -g 300x200 -D
still x-transient-nodelete 1024x768 -g 400x300 -D -T 200x100
still x-fixed 1024x768 -g 300x200 -f
still x-motif-title 1024x768 -g 300x200 -M 8
still x-motif-none 1024x768 -g 300x200 -M 0
still x-motif-border 1024x768 -g 300x200 -M 2
still x-dialog 1024x768 -g 300x200 -y DIALOG
still x-toolbar 1024x768 -g 300x200 -y TOOLBAR
still x-splash 1024x768 -g 300x200 -y SPLASH
still x-iconic 1024x768 -g 300x200 -i iconic
still x-app 1024x768 -g 300x200 -a Demo
# WMWindowAttributes for WM_CLASS xsolid.XSolid, above the application
# icon row (not drawn yet).
ENV="HOME_SETUP=$(attributes notitle) REGION=0,0,1024,704"
still x-attr-notitle 1024x768 -g 300x200
ENV="HOME_SETUP=$(attributes buttons) REGION=0,0,1024,704"
still x-attr-buttons 1024x768 -g 300x200
ENV="HOME_SETUP=$(attributes notitle) REGION=0,0,1024,704"
still x-attr-over-motif 1024x768 -g 300x200 -M 8
ENV=

input x-click-focus 1024x768 '-g 300x200 -n 2' 'motion 510 267; down 1; up 1'
input x-close 1024x768 '-g 300x200+200+0 -n 2' 'motion 355 11; down 1; up 1'
input x-nodelete-click 1024x768 '-g 300x200+200+0 -D' 'motion 490 11; down 1; up 1'
input x-nodelete-dblclick 1024x768 '-g 300x200+200+0 -D' 'motion 490 11; down 1; up 1; down 1; up 1'
input x-ctrl-kill 1024x768 '-g 300x200+200+0 -n 2' 'motion 490 11; keydown Control_L; down 1; up 1; keyup Control_L'

exit "$FAILED"
