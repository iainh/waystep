#!/bin/sh
# Compares dragging a window across the screen edge to the next workspace
# (moveres.c's checkWorkspaceChange) in Window Maker and waystep: runs
# scripts/scenarios/edge-cross.txt through scripts/compare-input.sh with
# the reference's HOME seeded with DontLinkWorkspaces = NO (wmaker does
# not pick up defaults written while it runs); waystep sets it with
# `wm set`. Writes .amp/in/artifacts/cmp-edge-cross-{ref,ours,diff}.png
# and exits with compare-input.sh's status.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d "$ROOT/.amp/in/edgecmp.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
cat >"$TMP/seed" <<EOF
#!/bin/sh
set -eu
mkdir -p "\$HOME/GNUstep/Defaults"
cp '$ROOT/deps/wmaker-prefix/etc/WindowMaker/WindowMaker' "\$HOME/GNUstep/Defaults/"
'$ROOT/deps/wmaker-prefix/bin/wdwrite' WindowMaker DontLinkWorkspaces NO
EOF
chmod +x "$TMP/seed"
status=0
REF_HOME_SETUP=$TMP/seed "$ROOT/scripts/compare-input.sh" edge-cross 1024x768 \
	'-g 300x200 -t Untitled -c ffffff' "$ROOT/scripts/scenarios/edge-cross.txt" || status=$?
exit "$status"
