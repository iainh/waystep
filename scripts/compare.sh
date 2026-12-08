#!/bin/sh
# Compares real Window Maker with waystep for one test client scenario.
#
# Usage: scripts/compare.sh NAME WxH [client args...]
#
# The reference runs tools/xsolid ARGS under wmaker (scripts/ref-capture.sh);
# waystep runs tools/wlsolid ARGS headless. Both use fresh temporary HOMEs.
# Writes .amp/in/artifacts/cmp-NAME-{ref,ours,diff}.png and exits with
# pngdiff's status: 0 identical, 1 different, 2 error.
#
# Environment:
#   OURS_DELAY  milliseconds before waystep captures (default 1500)
#   REGION      X,Y,W,H to compare only part of the screen
set -eu

[ $# -ge 2 ] || { echo "usage: $0 NAME WxH [client args...]" >&2; exit 2; }
NAME=$1
SIZE=$2
shift 2
case "$NAME" in *[!A-Za-z0-9._-]*|'') echo "bad name: $NAME" >&2; exit 2 ;; esac
W=${SIZE%x*}
H=${SIZE#*x}
case "$W$H" in *[!0-9]*|'') echo "bad size: $SIZE" >&2; exit 2 ;; esac

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$ROOT/tools
ART=$ROOT/.amp/in/artifacts
[ -x "$ROOT/zig-out/bin/waystep" ] || { echo "missing zig-out/bin/waystep; run zig build" >&2; exit 2; }
for t in xsolid wlsolid pngdiff; do
	[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/compare.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

# quote ARG: ARG as one single-quoted shell word.
quote() {
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}
ARGS=
for a in "$@"; do ARGS="$ARGS $(quote "$a")"; done

# 1. The reference. The hook starts xsolid in the background; ref-capture
#    waits for the screen to settle before capturing.
HOOK=$TMP/hook.sh
{
	echo '#!/bin/sh'
	echo 'set -eu'
	echo "$(quote "$T/xsolid")$ARGS >/dev/null 2>&1 &"
	echo 'sleep 1'
} >"$HOOK"
chmod +x "$HOOK"
"$ROOT/scripts/ref-capture.sh" "$ART/cmp-$NAME-ref.png" "$W" "$H" "$HOOK"

# 2. waystep, headless, with a fresh HOME.
mkdir "$TMP/home"
env HOME="$TMP/home" timeout 60 "$ROOT/zig-out/bin/waystep" --headless "${W}x${H}" --system-fontconfig \
	--capture "$ART/cmp-$NAME-ours.png" --capture-delay "${OURS_DELAY:-1500}" \
	-s "exec $(quote "$T/wlsolid")$ARGS" >"$TMP/waystep.log" 2>&1 || {
	tail -n 20 "$TMP/waystep.log" >&2
	echo "waystep failed" >&2
	exit 2
}

# 3. The difference.
set -- "$ART/cmp-$NAME-ref.png" "$ART/cmp-$NAME-ours.png" "$ART/cmp-$NAME-diff.png"
[ -z "${REGION:-}" ] || set -- "$@" --region "$REGION"
status=0
"$T/pngdiff" "$@" || status=$?
exit "$status"
