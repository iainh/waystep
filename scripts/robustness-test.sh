#!/bin/sh
# Runs waystep headless under conditions it should survive: broken or
# missing configuration, a missing install, Xwayland failing, clients
# killed in the middle of a move or resize, and outputs unplugged while in
# use. Prints one line per check and exits 1 if any failed.
#
# Usage: scripts/robustness-test.sh [PREFIX]
#
# PREFIX is where waystep is installed (default: zig-out). Build it with
# -Dleak-check so that memory still allocated at exit fails the check:
#
#   zig build -Dleak-check --prefix .amp/in/leak
#   scripts/robustness-test.sh .amp/in/leak
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$ROOT/tools

if [ "${1:-}" = --inner ]; then
	TMP=${RT_TMP:?}
	CTL=$RT_PREFIX/bin/waystepctl
	exec >"$TMP/inner.log" 2>&1
	trap '"$CTL" quit >/dev/null 2>&1 || true' EXIT
	ctl() { "$CTL" "$@" || true; }
	# drag X Y DX DY: press button 1 at X,Y and move by DX,DY in steps.
	drag() {
		ctl motion "$1" "$2"
		ctl button 1 press
		sleep 0.05
		i=1
		while [ $i -le 4 ]; do
			ctl motion $(($1 + $3 * i / 4)) $(($2 + $4 * i / 4))
			sleep 0.05
			i=$((i + 1))
		done
	}
	geometry() { "$CTL" wm geometry || echo "0 0 0 0"; }
	case $RT_CASE in
	hotplug)
		"$T/wlsolid" -g 300x200 -t A -c ffffff >/dev/null 2>&1 &
		sleep 1
		set -- $(geometry)
		drag $(($1 + 60)) $(($2 + 8)) 600 100
		ctl button 1 release
		ctl motion 900 300
		ctl button 3 click
		ctl output 1 scale 2
		ctl output 1 remove
		ctl key Escape
		ctl output add 800x600
		sleep 0.3
		set -- $(geometry)
		drag $(($1 + 60)) $(($2 + 8)) 400 0
		ctl output 1 remove
		ctl motion 100 100
		ctl button 1 release
		# Unplugged while a program has it turned off: the output it
		# would be turned back on as goes with it.
		"$T/wlproto" power off >/dev/null 2>&1 || true
		ctl output 0 remove
		ctl button 3 click
		ctl key Escape
		ctl output add 640x480
		sleep 0.3
		ctl key Shift_L
		ctl capture "$TMP/shot.png"
		;;
	busy)
		"$T/wlproto" panel top 24 cc3333 >/dev/null 2>&1 &
		ctl wm set OpaqueResize yes
		for kind in wl x; do
			for what in move resize; do
				if [ $kind = wl ]; then
					"$T/wlsolid" -g 300x200 -t W -c ffffff >/dev/null 2>&1 &
				else
					"$T/xsolid" -g 300x200 -t W -c ffffff >/dev/null 2>&1 &
				fi
				P=$!
				sleep 1.2
				set -- $(geometry)
				if [ $what = move ]; then
					drag $(($1 + 100)) $(($2 + 8)) 120 80
				else
					drag $(($1 + $3 - 4)) $(($2 + $4 + 26)) 60 40
				fi
				kill -9 "$P"
				sleep 0.4
				ctl motion 400 400
				ctl button 1 release
			done
		done
		"$T/wlsolid" -g 200x150 -t B -c 3366cc -T 100x80 >/dev/null 2>&1 &
		sleep 1
		ctl workspace new
		ctl workspace switch 2
		ctl workspace rename 2 'x$y'
		ctl workspace switch 1
		ctl wm action maximize
		ctl wm action fullscreen
		ctl wm action fullscreen
		ctl dialog info
		ctl dialog close
		ctl dialog legal
		ctl dialog close
		ctl motion 600 460
		ctl button 3 click
		ctl key Escape
		ctl output 0 scale 2
		ctl capture "$TMP/scaled.png"
		ctl output 0 scale 1
		"$T/wlproto" lock 300 112233 >/dev/null 2>&1 || true
		ctl session save
		ctl capture "$TMP/shot.png"
		;;
	workspaces)
		# The workspace shown is deleted, with the pager on; then the
		# pointer goes over the Clip and clicks it.
		ctl workspace set pager on
		ctl workspace new
		ctl workspace delete 2
		ctl motion 30 30
		ctl button 1 click
		ctl capture "$TMP/shot.png"
		;;
	clip-timers)
		# The second workspace's Clip collapses by itself and holds an
		# icon; deleting the workspace detaches it, which starts the
		# collapse timer, and the timer runs out after the Clip has gone.
		ctl workspace delete 2
		sleep 1.5
		ctl capture "$TMP/shot.png"
		;;
	icon-drag-exit)
		# An X client's application icon, first in the icon yard at the
		# bottom left, is dragged; its client goes away mid-drag.
		"$T/xsolid" -g 200x100 -t X -a dragged -c 33cc66 >/dev/null 2>&1 &
		P=$!
		sleep 1.5
		ctl motion 32 448
		ctl button 1 press
		ctl motion 52 428
		ctl motion 72 408
		kill -9 "$P"
		sleep 0.5
		ctl motion 92 388
		ctl button 1 release
		ctl capture "$TMP/shot.png"
		;;
	drawers)
		# A drawer saved far above the Dock, as after a taller output went
		# away; then a drawer is added.
		ctl icons adddrawer
		ctl capture "$TMP/shot.png"
		;;
	drawer-remove)
		# A drawer below the Dock whose one icon has no command is removed:
		# the icon cannot go to the Dock. The pointer then goes over it.
		ctl icons appsettings drawer 0 command=
		ctl icons removedrawer 0
		ctl motion 600 90
		ctl button 1 click
		ctl capture "$TMP/shot.png"
		;;
	no-outputs)
		# The only output goes. An application starts, so its icon is
		# placed, and the look changes; then the output comes back and
		# the workspace changes, which puts the Clip on its level again.
		ctl output 0 remove
		"$T/xsolid" -g 200x100 -t X -a nooutput -c 33cc66 >/dev/null 2>&1 &
		sleep 1.5
		"$RT_PREFIX/bin/waystep-wdwrite" WindowMaker FrameBorderColor red
		sleep 1
		ctl workspace new
		ctl workspace switch 1
		ctl output add 640x480
		sleep 0.3
		ctl motion 30 30
		ctl capture "$TMP/shot.png"
		;;
	icon-menu)
		# A drawer's menu is held open when the drawer is removed; then
		# the button is released on an entry of the menu.
		ctl motion 600 90
		ctl button 3 press
		ctl icons removedrawer 0
		ctl motion 570 334
		ctl button 3 release
		ctl capture "$TMP/shot.png"
		;;
	icon-cache-name)
		# A docked application whose app_id has slashes starts, and
		# its icon is cached.
		"$T/wlsolid" -a a/b -I 48 -t ab >/dev/null 2>&1 &
		sleep 1.5
		ctl capture "$TMP/shot.png"
		;;
	dockapp-group)
		# A dockapp with an ordinary window in its group loses its main
		# window first; then the client goes, taking the other window.
		"$T/xdockapp" -a grouped -w -x 1500 >/dev/null 2>&1 &
		P=$!
		sleep 2.5
		kill "$P"
		sleep 0.5
		ctl capture "$TMP/shot.png"
		;;
	restart)
		# A WayStep that picks its backend itself, here nested in this
		# one, restarts as the root menu's Restart does: the same process
		# must come back and answer.
		"$RT_PREFIX/bin/waystep" --system-fontconfig >"$TMP/nested.log" 2>&1 &
		NP=$!
		i=0
		until NAME=$(sed -n 's/.*Running on WAYLAND_DISPLAY=//p' "$TMP/nested.log" | head -1) && [ -n "$NAME" ]; do
			i=$((i + 1))
			[ $i -lt 100 ] || exit 1
			sleep 0.1
		done
		NCTL="env WAYSTEP_SOCKET=$XDG_RUNTIME_DIR/waystep-$NAME.sock $CTL"
		$NCTL mods none
		kill -USR1 "$NP"
		sleep 2
		ok=yes
		kill -0 "$NP" 2>/dev/null || ok=no
		timeout 3 $NCTL mods none || ok=no
		tail -n 5 "$TMP/nested.log"
		$NCTL quit || kill "$NP" 2>/dev/null || true
		[ $ok = yes ] || exit 1
		ctl capture "$TMP/shot.png"
		;;
	huge-delays)
		# Step delays past what a timer takes are refused, not cast.
		"$T/wlsolid" -g 300x200 -t A -c ffffff >/dev/null 2>&1 &
		sleep 1
		ctl workspace pager delay 3000000000
		ctl workspace pager
		sleep 0.5
		ctl key Escape
		ctl anim delay 3000000000
		ctl icons iconify
		sleep 0.5
		ctl anim delay default
		ctl workspace pager delay default
		ctl capture "$TMP/shot.png"
		;;
	launch-fails)
		# The docked command does not exist, so the launch ends at once:
		# a second later the icon must look as it did before, with no
		# launching stipple or bounce, and take a new launch.
		sleep 0.5
		ctl capture "$TMP/before.png"
		ctl motion 608 96
		ctl button 1 click
		ctl button 1 click
		sleep 1
		ctl capture "$TMP/shot.png"
		"$T/pngdiff" "$TMP/before.png" "$TMP/shot.png" --region 576,64,64,64 || exit 1
		;;
	pipe-menu)
		# The root menu's first entry is a pipe menu whose command
		# does not write for 30 seconds; dragging onto it must not stop
		# the compositor that long.
		ctl motion 300 200
		ctl button 3 press
		sleep 0.3
		timeout 6 "$CTL" motion 290 237 || exit 1
		ctl button 3 release
		ctl key Escape
		ctl capture "$TMP/shot.png"
		;;
	*)
		"$T/wlsolid" -g 300x200 -t A -c ffffff >/dev/null 2>&1 &
		[ -n "${RT_NO_X:-}" ] || "$T/xsolid" -g 200x100 -t X -c 33cc66 >/dev/null 2>&1 &
		sleep 1.5
		ctl motion 600 460
		ctl button 3 click
		ctl key Escape
		ctl dialog info
		ctl dialog close
		ctl capture "$TMP/shot.png"
		;;
	esac
	echo DONE
	exit 0
fi

PREFIX=$(cd "${1:-$ROOT/zig-out}" && pwd)
[ -x "$PREFIX/bin/waystep" ] || { echo "missing $PREFIX/bin/waystep; run zig build" >&2; exit 2; }
for t in wlsolid xsolid xdockapp wlproto; do
	[ -x "$T/$t" ] || { echo "missing tools/$t; run make -C tools" >&2; exit 2; }
done

failed=0
# check NAME [SIZES] [ENV...]: runs the session for case NAME after the
# setup the caller did in $H, and checks it ran to the end cleanly.
check() {
	name=$1
	sizes=$2
	shift 2
	set +e
	env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u XDG_CACHE_HOME -u XDG_DATA_HOME \
		HOME="$H" XDG_CONFIG_DIRS=/nonexistent RT_TMP="$TMP" RT_PREFIX="$PREFIX" RT_CASE="$name" "$@" \
		timeout 120 "$PREFIX/bin/waystep" --headless "$sizes" --system-fontconfig \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1
	rc=$?
	set -e
	why=""
	[ $rc -eq 0 ] || why="exit status $rc"
	grep -q DONE "$TMP/inner.log" 2>/dev/null || why="${why:+$why, }the session did not finish"
	[ -s "$TMP/shot.png" ] || why="${why:+$why, }no capture"
	bad=$(grep -E 'leaked|panic|Segmentation fault|reached unreachable|integer overflow|index out of bounds' "$TMP/waystep.log" | head -5 || true)
	[ -z "$bad" ] || why="${why:+$why, }$bad"
	if [ -z "$why" ]; then
		echo "ok   $name"
	else
		echo "FAIL $name: $why"
		tail -n 15 "$TMP/waystep.log"
		failed=1
	fi
}

# Each case gets a fresh HOME; seed_config gives it the configuration an
# earlier start would have left.
new_home() {
	TMP=$(mktemp -d "$ROOT/.amp/in/robust.XXXXXX")
	H=$TMP/home
	mkdir "$H"
	CFG=$H/.config/waystep
}
done_home() {
	chmod -R u+rwx "${TMP:?}"
	rm -rf "${TMP:?}"
}
seed_config() {
	mkdir -p "$CFG"
	cp "$PREFIX/etc/waystep/Settings" "$CFG/Settings"
}
mkdir -p "$ROOT/.amp/in"
trap 'if [ -n "${TMP:-}" ] && [ -d "$TMP" ]; then chmod -R u+rwx "$TMP"; rm -rf "$TMP"; fi' EXIT

new_home
check busy 640x480
# A workspace name with '$' is saved and read back.
set +e
env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u XDG_CACHE_HOME -u XDG_DATA_HOME \
	HOME="$H" XDG_CONFIG_DIRS=/nonexistent timeout 30 "$PREFIX/bin/waystep" --headless 320x240 --no-xwayland \
	-s "sleep 1; '$PREFIX/bin/waystepctl' workspace list >'$TMP/list'; '$PREFIX/bin/waystepctl' quit" >"$TMP/second.log" 2>&1
set -e
if grep -q 'x\$y' "$TMP/list" 2>/dev/null; then echo "ok   busy: the saved state reads back"; else
	echo "FAIL busy: the saved state reads back: $(cat "$TMP/list" 2>/dev/null)"
	failed=1
fi
done_home

new_home
check hotplug 640x480,800x600
done_home

new_home
check workspaces 640x480
done_home

new_home
mkdir -p "$H/.local/state/waystep"
cat >"$H/.local/state/waystep/State" <<'EOF'
{
  Workspaces = (
    { Name = Main; },
    { Name = Two; Clip = { AutoCollapse = Yes; Applications = (
      { Command = "true"; Name = "app.App"; Position = "1,0"; }
    ); }; }
  );
}
EOF
check clip-timers 640x480
done_home

new_home
check icon-drag-exit 640x480
done_home

new_home
mkdir -p "$H/.local/state/waystep"
cat >"$H/.local/state/waystep/State" <<'EOF'
{
  Drawers = (
    { Name = Far; Position = "576,-1000"; Dock = { Applications = (); }; }
  );
}
EOF
check drawers 640x480
done_home

new_home
mkdir -p "$H/.local/state/waystep"
cat >"$H/.local/state/waystep/State" <<'EOF'
{
  Drawers = (
    { Name = One; Position = "576,64"; Dock = { Applications = (
      { Command = "true"; Name = "app.App"; Position = "1,0"; }
    ); }; }
  );
}
EOF
check drawer-remove 640x480
done_home

new_home
check no-outputs 640x480
done_home

new_home
mkdir -p "$H/.local/state/waystep"
cat >"$H/.local/state/waystep/State" <<'EOF'
{
  Drawers = (
    { Name = Menu; Position = "576,64"; Dock = { Applications = (); }; }
  );
}
EOF
check icon-menu 640x480
done_home

new_home
check dockapp-group 640x480
done_home

# The icon cache names files after the application's instance and class,
# which are the client's: slashes in them stay in the file name instead of
# reaching other directories, here one made to catch it.
new_home
mkdir -p "$H/.local/state/waystep" "$H/.cache/waystep/CachedPixmaps/a/b.a"
cat >"$H/.local/state/waystep/State" <<'EOF'
{
  Dock = { Position = "576,0"; Applications = (
    { Command = "-"; Name = Logo.WMDock; Position = "0,0"; },
    { Command = "true"; Name = "a/b.a/b"; Position = "0,1"; }
  ); };
}
EOF
check icon-cache-name 640x480
if [ -e "$H/.cache/waystep/CachedPixmaps/a_b.a_b.png" ] && [ -z "$(ls -A "$H/.cache/waystep/CachedPixmaps/a/b.a")" ]; then
	echo "ok   icon-cache-name: the file stays in the cache"
else
	echo "FAIL icon-cache-name: the icon was not cached as a_b.a_b.png alone"
	failed=1
fi
done_home

new_home
check restart 640x480
done_home

new_home
mkdir -p "$H/.local/state/waystep"
cat >"$H/.local/state/waystep/State" <<'EOF'
{
  Workspace = "-2147483648";
  Applications = (
    { Command = "true"; Name = "app.App"; Workspace = "-2147483648"; }
  );
}
EOF
check lowest-workspace-number 640x480
done_home

new_home
seed_config
HOME=$H "$PREFIX/bin/waystep-wdwrite" Settings EnableWorkspacePager YES
check huge-delays 640x480
done_home

new_home
mkdir -p "$H/.local/state/waystep"
cat >"$H/.local/state/waystep/State" <<'EOF'
{
  Dock = { Applications = (
    { Command = "/nonexistent/app"; Name = "app.App"; Position = "0,1"; }
  ); };
}
EOF
check launch-fails 640x480
done_home

new_home
mkdir -p "$CFG"
printf '("Menu", ("Slow", OPEN_MENU, "| sleep 30"), ("X", EXEC, "true"))\n' >"$CFG/RootMenu"
check pipe-menu 640x480
done_home

new_home
check fresh-home 640x480
done_home

new_home
seed_config
chmod 000 "$CFG/Settings"
check unreadable-config 640x480
done_home

new_home
seed_config
printf '{ Broken = (\n' >"$CFG/Settings"
printf '(not a dictionary)\n' >"$CFG/WindowAttributes"
printf '("Menu", ("X", EXEC' >"$CFG/RootMenu"
mkdir -p "$H/.local/state/waystep"
printf '{Dock = {Applications = (1, {Command = 3;}); Position = "a,b";}; Workspaces = 7; Clip = ();}\n' \
	>"$H/.local/state/waystep/State"
check malformed-domains 640x480
done_home

new_home
seed_config
rm "$CFG/Settings"
mkdir "$CFG/Settings"
check config-is-a-directory 640x480
done_home

new_home
seed_config
for kv in 'FTitleBack=(tpixmap, /nonexistent.xpm, black)' 'WorkspaceBack=(spixmap, /nonexistent.png, black)' \
	'IconBack=(cpixmap, nothing.png, red)' 'MenuStyle=bogus' 'WindowTitleFont="No Such Font:size=0"'; do
	HOME=$H "$PREFIX/bin/waystep-wdwrite" Settings "${kv%%=*}" "${kv#*=}"
done
check missing-images-and-fonts 640x480
done_home

new_home
check no-global-defaults 640x480 WAYSTEP_PKGCONFDIR=/nonexistent
done_home

new_home
check no-data-directory 640x480 WAYSTEP_PKGDATADIR=/nonexistent
done_home

new_home
check xwayland-fails 640x480 WLR_XWAYLAND=/bin/false
done_home

new_home
G=$H/GNUstep
mkdir -p "$G/Defaults" "$G/Library/WindowMaker/Pixmaps" "$G/Library/WindowMaker/Styles"
printf '{ broken' >"$G/Defaults/WindowMaker"
printf '(1, 2' >"$G/Defaults/WMState"
mkdir "$G/Defaults/WMRootMenu"
for f in a b c; do printf '%s' "$f" >"$G/Library/WindowMaker/Pixmaps/$f.xpm"; done
chmod 000 "$G/Library/WindowMaker/Pixmaps/b.xpm"
mkfifo "$G/Library/WindowMaker/Pixmaps/fifo"
ln -s loop "$G/Library/WindowMaker/Styles/loop"
check broken-gnustep 640x480
if [ -f "$H/.local/share/waystep/Pixmaps/c.xpm" ]; then echo "ok   broken-gnustep: the rest of Pixmaps is imported"; else
	echo "FAIL broken-gnustep: the rest of Pixmaps is imported"
	failed=1
fi
done_home

exit $failed
