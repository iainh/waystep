#!/bin/sh
# Presses every key binding in headless sessions of their own and checks
# that waystep survives each one.
#
# Usage: scripts/keybinding-test.sh [PREFIX]
#
# PREFIX is where waystep is installed (default: zig-out). The bindings are
# those src/keybind.zig lists, each bound to a key of its own in a
# temporary HOME. Every one is pressed with no window, with a Wayland
# window, with an X window, with a shaded window, and with a client that is
# killed right after the press; twice in a row each time, so that the
# second press meets the first one's animation. That is with Twist; the
# Wayland window and the killed client repeat for the other
# IconificationStyles but Random, which picks one of them. All of it runs
# with the software renderer and, where there is a render node, with GLES2,
# which draws outlines and shadows by other code.
# Prints one line per session and exits 1 if any failed.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$ROOT/tools

if [ "${1:-}" = --inner ]; then
	TMP=${KT_TMP:?}
	CTL=$KT_PREFIX/bin/waystepctl
	exec 2>/dev/null
	P=
	trap '[ -z "$P" ] || kill -9 "$P" || true; "$CTL" quit >/dev/null || true' EXIT

	# press MODS KEY: prints waystep's answer.
	press() {
		"$CTL" mods $(echo "$1" | tr + ' ') >/dev/null
		"$CTL" key "$2"
		"$CTL" mods none >/dev/null
	}
	# Closes what the key opened: a menu, a panel, the overview.
	settle() {
		"$CTL" key Escape >/dev/null || true
		"$CTL" key Escape >/dev/null || true
	}
	# window KIND: a focused window of a new client.
	window() {
		[ -z "$P" ] || { kill -9 "$P" || true; wait "$P" || true; }
		P=
		[ "$1" != none ] || return 0
		case $1 in
		x) "$T/xsolid" -g 300x200 -t X -c 33cc66 >/dev/null & ;;
		*) "$T/wlsolid" -g 300x200 -t W -c ffffff >/dev/null & ;;
		esac
		P=$!
		i=0
		until "$CTL" wm geometry | grep -q '^[0-9-]'; do
			i=$((i + 1))
			[ $i -lt 60 ] || { echo "no $1 window before $2" >>"$TMP/bad"; return 0; }
			sleep 0.05
		done
		[ "$1" != shaded ] || { press $SHADE >/dev/null; sleep 0.1; }
	}

	SHADE=$(awk '$1 == "ShadeKey" { print $2, $3 }' "$TMP/keys")
	for kind in $KT_KINDS; do
		while read -r name mods key; do
			echo "$kind $name" >"$TMP/at"
			window "$kind" "$name"
			# The overview still closing takes the key instead.
			for i in 1 2 3 4 5; do
				r=$(press "$mods" "$key") || exit 1
				[ "$r" != "ok: not bound" ] || { sleep 0.2; continue; }
				break
			done
			[ "$r" = ok ] || echo "$kind $name: $r" >>"$TMP/bad"
			if [ "$kind" = killed ]; then
				kill -9 "$P" || true
				wait "$P" || true
				P=
			fi
			press "$mods" "$key" >/dev/null || exit 1
			sleep 0.05
			settle
			[ "$("$CTL" mods none)" = ok ] || exit 1
		done <"$TMP/keys"
	done
	"$CTL" workspace switch 1 >/dev/null
	"$CTL" capture "$TMP/shot.png" >/dev/null || exit 1
	echo DONE >"$TMP/done"
	exit 0
fi

PREFIX=$(cd "${1:-$ROOT/zig-out}" && pwd)
[ -x "$PREFIX/bin/waystep" ] || { echo "missing $PREFIX/bin/waystep; run zig build" >&2; exit 2; }
for t in wlsolid xsolid; do
	[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/keys.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

# OPTION MODS KEY for every option in option_names, with the modifiers as
# waystepctl names them.
sed -n '/^const option_names/,/^};/p' "$ROOT/src/keybind.zig" | grep -o '"[A-Za-z0-9]*"' | tr -d '"' |
	awk 'BEGIN { split("logo logo+ctrl logo+alt", m, " "); k = "abcdefghijklmnopqrstuvwxyz0123456789" }
		{ n = NR - 1; print $1, m[int(n / 36) + 1], substr(k, n % 36 + 1, 1) }' >"$TMP/all-keys"
count=$(wc -l <"$TMP/all-keys")
[ "$count" -gt 0 ] && [ "$count" -le 108 ] || { echo "cannot bind $count options" >&2; exit 2; }

failed=0
# session RENDERER STYLE KINDS
# No D-Bus: the machine going to sleep would lock the session under test.
session() {
	S=$TMP/$1-$2
	mkdir -p "$S/home/.config/waystep" "$S/run"
	chmod 700 "$S/run"
	cp "$TMP/all-keys" "$S/keys"
	{
		echo "{ IconificationStyle = $2; EnableWorkspacePager = YES; AdvanceToNewWorkspace = YES;"
		sed 's/logo/Mod4/; s/ctrl/Control/; s/alt/Mod1/; s/^\([^ ]*\) \([^ ]*\) \(.*\)$/\1 = "\2+\3";/' "$S/keys"
		echo "}"
	} >"$S/home/.config/waystep/Settings"
	set +e
	env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u XDG_CACHE_HOME -u XDG_DATA_HOME \
		HOME="$S/home" XDG_RUNTIME_DIR="$S/run" XDG_CONFIG_DIRS=/nonexistent \
		DBUS_SYSTEM_BUS_ADDRESS=unix:path=/nonexistent DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent \
		KT_TMP="$S" KT_PREFIX="$PREFIX" KT_KINDS="$3" \
		WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=1 WLR_RENDERER="$1" \
		timeout 300 "$PREFIX/bin/waystep" --system-fontconfig -s "exec sh '$0' --inner" >"$S/log" 2>&1
	rc=$?
	set -e
	why=
	[ $rc -eq 0 ] || why="exit status $rc"
	[ -f "$S/done" ] || why="${why:+$why, }stopped at $(cat "$S/at" 2>/dev/null || echo the start)"
	bad=$(grep -E 'leaked|panic|Segmentation fault' "$S/log" | head -3 || true)
	[ -z "$bad" ] || why="${why:+$why, }$bad"
	[ ! -s "$S/bad" ] || why="${why:+$why, }$(head -5 "$S/bad")"
	if [ -z "$why" ]; then
		echo "ok   $1 $2: $count bindings with $3"
	else
		echo "FAIL $1 $2: $why"
		grep -A 12 -m 1 panic "$S/log" || tail -n 10 "$S/log"
		failed=1
	fi
}

renderers=pixman
for node in /dev/dri/renderD*; do
	[ ! -r "$node" ] || renderers="pixman gles2"
done
for renderer in $renderers; do
	session "$renderer" Twist "none wl x shaded killed"
	for style in Zoom Flip Genie None; do
		session "$renderer" "$style" "wl killed"
	done
done
exit $failed
