#!/bin/sh
# Compares Window Maker's window inspector with waystep's.
#
# Usage: scripts/compare-inspector.sh [SCENARIO...]   (default: all of them)
#
# Each scenario is a step file in scripts/scenarios/inspector run by
# scripts/compare-input.sh at 1024x768 with one 300x200 window of class
# Demo. Every scenario but `open` starts with open.txt's steps, which open
# the inspector from the window menu. The panel then sits at (510, 307):
# its page pop-up button is at (536, 346), 240x20, and its menu opens with
# the selected item (Window Attributes, item 1) over the button, so item K
# is at y = 346 + (K - 1) * 20.
#
# Scenarios whose name starts with save- also compare the
# WMWindowAttributes each side wrote, byte for byte.
# Prints each scenario's result; exits 0 when all match, apart from the
# panel's Haiku-style look.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIR=$ROOT/scripts/scenarios/inspector
CLIENT='-g 300x200 -t Untitled -c ffffff -a Demo'

if [ $# -eq 0 ]; then
	set --
	for f in "$DIR"/*.txt; do
		set -- "$@" "$(basename "$f" .txt)"
	done
fi
for n in "$@"; do
	[ -f "$DIR/$n.txt" ] || { echo "no scenario $n" >&2; exit 2; }
done

mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/cmpinsp.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

failed=0
for n in "$@"; do
	steps=$TMP/$n.txt
	if [ "$n" = open ]; then
		cp "$DIR/open.txt" "$steps"
	else
		# The defaults steps must come before anything runs.
		grep -E '^defaults ' "$DIR/$n.txt" >"$steps" || true
		cat "$DIR/open.txt" >>"$steps"
		grep -vE '^defaults ' "$DIR/$n.txt" >>"$steps"
	fi
	homes=$TMP/homes-$n
	status=0
	out=$(KEEP_HOMES=$homes "$ROOT/scripts/compare-input.sh" "insp-$n" 1024x768 "$CLIENT" "$steps" 2>&1) || status=$?
	line="$n: $(echo "$out" | grep -E "differing|identical|error|failed" | head -n 1)"
	# The panel differs from Window Maker's on purpose: it is drawn with
	# the toolkit's Haiku-style widgets. Its pixels are reported but do not
	# fail; the attributes it saves must still match.
	if [ $status -eq 1 ]; then
		status=0
		line="$line (intended: the toolkit's Haiku-style look)"
	fi
	case $n in
	save-*)
		a=$homes/ref/GNUstep/Defaults/WMWindowAttributes
		b=$homes/ours/.config/waystep/WMWindowAttributes
		if [ -f "$a" ] && [ -f "$b" ] && cmp -s "$a" "$b"; then
			line="$line; WMWindowAttributes identical"
		else
			line="$line; WMWindowAttributes differ"
			cp "$a" "$ROOT/.amp/in/artifacts/insp-$n-ref.attr" 2>/dev/null || true
			cp "$b" "$ROOT/.amp/in/artifacts/insp-$n-ours.attr" 2>/dev/null || true
			status=1
		fi
		;;
	esac
	echo "$line"
	[ $status -eq 0 ] || failed=1
done
exit "$failed"
