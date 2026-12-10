#!/bin/sh
# Usage: scripts/windowmaker-icons.sh DIR
#
# Writes to DIR a copy of the built global defaults (zig-out/etc/waystep)
# whose WMWindowAttributes names Window Maker's XPM icons in place of
# WayStep's own PNG icons. The comparison scripts set WAYSTEP_PKGCONFDIR
# to DIR, so WayStep's Dock, Clip, drawers and panels show the same icons
# as the reference Window Maker. Its WindowMaker domain also turns off
# WindowShadows, which Window Maker does not draw.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
[ $# -eq 1 ] || { echo "usage: $0 DIR" >&2; exit 2; }
ETC=$ROOT/zig-out/etc/waystep
[ -f "$ETC/WMWindowAttributes" ] || { echo "missing $ETC; run zig build" >&2; exit 2; }
mkdir -p "$1"
cp "$ETC"/* "$1"/
sed 's/\.png;/.xpm;/' "$ETC/WMWindowAttributes" >"$1/WMWindowAttributes"
[ "$(tail -n 1 "$ETC/WindowMaker")" = "}" ] || { echo "$ETC/WindowMaker does not end with }" >&2; exit 2; }
{
	sed '$d' "$ETC/WindowMaker"
	printf '\tWindowShadows = NO;\n}\n'
} >"$1/WindowMaker"
