#!/bin/sh
# Compares waystep with real Window Maker for the configuration scenarios:
# themes from a user WindowMaker domain (gradients, pixmaps, fonts,
# justification, border width), reloading it while running, window
# attributes from WMWindowAttributes, and key bindings.
#
# Usage: scripts/config-scenarios.sh [NAME...]   (default: all)
#
# Each scenario prints its pngdiff region line; the script exits 1 when
# any of them differs. The files the scenarios install are in
# scripts/testdata.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DATA=$ROOT/scripts/testdata
GLOBAL=$ROOT/deps/wmaker-prefix/etc/WindowMaker
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/cfgscen.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

# setup NAME FILE...: an executable that installs each FILE (a testdata
# file named DESC.DOMAIN) as $WM_CONFIG/DOMAIN. The global
# WindowMaker domain goes first so the reference's wmaker.inst does not
# run and overwrite WMWindowAttributes.
setup() {
	name=$1
	shift
	f=$TMP/$name.sh
	{
		echo '#!/bin/sh'
		echo 'set -eu'
		echo 'd=$WM_CONFIG'
		echo 'mkdir -p "$d"'
		# The reload seed runs while waystep runs, after it renamed the
		# domains, so it writes waystep's names.
		echo 'case $d in */waystep) s=Settings a=WindowAttributes ;; *) s=WindowMaker a=WMWindowAttributes ;; esac'
		echo "[ -e \"\$d/\$s\" ] || cp '$GLOBAL/WindowMaker' \"\$d/\$s\""
		for file in "$@"; do
			case ${file#*.} in
			WindowMaker) target='$s' ;;
			WMWindowAttributes) target='$a' ;;
			*) target=${file#*.} ;;
			esac
			echo "cp '$DATA/$file' \"\$d/$target\""
		done
	} >"$f"
	chmod +x "$f"
	echo "$f"
}

fail=0
# report NAME CMD...: runs a comparison and prints its result.
report() {
	n=$1
	shift
	out=$("$@" 2>&1) || true
	line=$(printf '%s\n' "$out" | grep '^region' || echo 'failed')
	echo "$n: $line"
	case "$line" in *': 0 differing'*) ;; *) fail=1 ;; esac
}

stock=$(setup stock)
theme=$(setup theme theme.WindowMaker)
pixmap=$(setup pixmap pixmap.WindowMaker)
reload=$(setup reload theme.WindowMaker)
buttons=$(setup buttons buttons.WMWindowAttributes)
notitle=$(setup notitle notitle.WMWindowAttributes)
keys=$(setup keys keys.WindowMaker)

C=$ROOT/scripts/compare.sh
I=$ROOT/scripts/compare-input.sh
ONE='-g 300x200 -t Untitled -c ffffff'
# A window with WM_CLASS gets an application icon in the bottom row,
# which waystep does not draw yet: compare the screen above it.
ABOVE_ICONS=0,0,1024,704

steps() {
	printf '%s\n' "$@" >"$TMP/steps-$n.txt"
	echo "$TMP/steps-$n.txt"
}

run() {
	n=$1
	case "$n" in
	default) report "$n" env HOME_SETUP="$stock" "$C" cfg-$n 1024x768 -g 300x200 ;;
	theme) report "$n" env HOME_SETUP="$theme" "$C" cfg-$n 1024x768 -g 300x200 ;;
	theme-two) report "$n" env HOME_SETUP="$theme" "$C" cfg-$n 800x600 -g 300x200 -n 2 ;;
	pixmap-two) report "$n" env HOME_SETUP="$pixmap" "$C" cfg-$n 800x600 -g 300x200 -n 2 ;;
	reload) report "$n" env HOME_SETUP="$stock" RELOAD_SETUP="$reload" OURS_DELAY=4000 "$C" cfg-$n 1024x768 -g 300x200 ;;
	attr-buttons) report "$n" env HOME_SETUP="$buttons" REGION=$ABOVE_ICONS "$C" cfg-$n 1024x768 -g 300x200 -a xsolid ;;
	attr-notitle) report "$n" env HOME_SETUP="$notitle" REGION=$ABOVE_ICONS "$C" cfg-$n 1024x768 -g 300x200 -a xsolid ;;
	key-lower)
		report "$n" env HOME_SETUP="$stock" "$I" cfg-$n 640x480 "$ONE" "$(steps \
			'client -g 200x150 -t Other -c 80c080' \
			'keydown Alt_L' 'key Down' 'keyup Alt_L' 'sleep 300')"
		;;
	key-vmax)
		report "$n" env HOME_SETUP="$keys" "$I" cfg-$n 640x480 "$ONE" "$(steps \
			'keydown Control_L' 'keydown Shift_L' 'key v' 'keyup Shift_L' 'keyup Control_L' 'sleep 500')"
		;;
	key-shade)
		report "$n" env HOME_SETUP="$keys" "$I" cfg-$n 640x480 "$ONE" "$(steps \
			'keydown Super_L' 'key s' 'keyup Super_L' 'sleep 500')"
		;;
	key-close)
		report "$n" env HOME_SETUP="$keys" "$I" cfg-$n 640x480 "$ONE" "$(steps \
			'client -g 200x150 -t Other -c 80c080' \
			'keydown Alt_L' 'key F4' 'keyup Alt_L' 'sleep 500')"
		;;
	key-unbound)
		# LowerKey = None: Alt+Down does nothing.
		report "$n" env HOME_SETUP="$keys" "$I" cfg-$n 640x480 "$ONE" "$(steps \
			'client -g 200x150 -t Other -c 80c080' \
			'keydown Alt_L' 'key Down' 'keyup Alt_L' 'sleep 300')"
		;;
	*)
		echo "unknown scenario: $n" >&2
		fail=1
		;;
	esac
}

[ $# -gt 0 ] || set -- default theme theme-two pixmap-two reload attr-buttons attr-notitle \
	key-lower key-vmax key-shade key-close key-unbound
for n in "$@"; do run "$n"; done
exit "$fail"
