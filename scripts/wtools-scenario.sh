#!/bin/sh
# Checks waystep's configuration tools (zig-out/bin/waystep-*) against
# Window Maker 0.96.0's (deps/wmaker-prefix/bin): each pair runs on the
# same files with its own temporary HOME, and the property lists Window
# Maker's tool writes into ~/GNUstep must be byte for byte the ones
# waystep's writes into the XDG directories, as must what they print.
# wmsetbg needs an X display, so it runs in a headless waystep's
# Xwayland.
#
# Then it checks that a running waystep applies waystep-setstyle and
# waystep-setbg live: the screen after each must match a waystep started
# with the change already made.
#
# Usage: scripts/wtools-scenario.sh
#
# Prints one line per check and exits 1 when any differs. Captures and
# waystep's logs go to .amp/in/artifacts/wtools-*.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=$ROOT/zig-out/bin
REF=$ROOT/deps/wmaker-prefix
SHARE=$REF/share/WindowMaker
GLOBAL=$REF/etc/WindowMaker
ART=$ROOT/.amp/in/artifacts
for t in setstyle getstyle seticons geticonset wdwrite wdread setbg; do
	[ -x "$BIN/waystep-$t" ] || { echo "missing $BIN/waystep-$t; run zig build" >&2; exit 2; }
done
[ -x "$REF/bin/wmsetbg" ] || { echo "missing $REF/bin; run scripts/build-ref-wmaker.sh" >&2; exit 2; }
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/wtools.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

# Neither side may see the caller's display or directories. waystep's
# global defaults are Window Maker's, so both start from the same files.
unset DISPLAY WAYLAND_DISPLAY XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
unset WMAKER_USER_ROOT GNUSTEP_USER_ROOT WAYSTEP_PKGCONFDIR
export LC_ALL=C
mkdir -p "$TMP/xdg/waystep" "$TMP/cwd"
cp "$GLOBAL/WindowMaker" "$TMP/xdg/waystep/Settings"
cp "$GLOBAL/WMWindowAttributes" "$TMP/xdg/waystep/WindowAttributes"
export XDG_CONFIG_DIRS=$TMP/xdg
R=$TMP/ref
O=$TMP/ours
# Where each side keeps the domains and theme packs.
RDEF=$R/GNUstep/Defaults
ODEF=$O/.config/waystep
RTHEMES=$R/GNUstep/Library/WindowMaker/Themes
OTHEMES=$O/.local/share/waystep/Themes

# fresh: new homes whose Settings and WindowAttributes (WindowMaker and
# WMWindowAttributes for the reference) are copies of the global ones, as
# wmaker.inst leaves them.
fresh() {
	rm -rf "${R:?}" "${O:?}"
	mkdir -p "$RDEF" "$ODEF" "$O/.local/state/waystep"
	cp "$GLOBAL/WindowMaker" "$GLOBAL/WMWindowAttributes" "$RDEF/"
	cp "$GLOBAL/WindowMaker" "$ODEF/Settings"
	cp "$GLOBAL/WMWindowAttributes" "$ODEF/WindowAttributes"
}

# unstyle [KEEP...]: drops the style options (getstyle's list) from both
# homes' WindowMaker, except KEEP. Intended difference: waystep-setstyle
# removes the style options a style leaves out, so they return to their
# defaults, where Window Maker's keeps the old values. From a domain
# without them both write the same file. Each option is on one line.
STYLE_OPTIONS="TitleJustify ClipTitleFont WindowTitleFont MenuTitleFont MenuTextFont IconTitleFont
LargeDisplayFont HighlightColor HighlightTextColor ClipTitleColor CClipTitleColor FTitleColor
PTitleColor UTitleColor FTitleBack PTitleBack UTitleBack ResizebarBack MenuTitleColor MenuTextColor
MenuDisabledColor MenuTitleBack MenuTextBack IconBack IconTitleColor IconTitleBack FrameBorderWidth
FrameBorderColor FrameFocusedBorderColor FrameSelectedBorderColor MenuStyle WindowTitleExtendSpace
MenuTitleExtendSpace MenuTextExtendSpace"
unstyle() {
	re=
	for o in $STYLE_OPTIONS; do
		case " $* " in *" $o "*) continue ;; esac
		re=${re:+$re|}$o
	done
	sed -i -E "/^[[:space:]]+($re) = .*;\$/d" "$RDEF/WindowMaker" "$ODEF/Settings"
}

# ref TOOL ARGS / ours TOOL ARGS: run a tool in its home, from $TMP/cwd,
# with its output in $TMP/{ref,ours}.out and its status in
# $TMP/{ref,ours}.status. The program's path in the output becomes PROG.
ref() {
	t=$1
	shift
	s=0
	(cd "$TMP/cwd" && HOME=$R PATH=$REF/bin:$PATH "$REF/bin/$t" "$@") >"$TMP/ref.raw" 2>"$TMP/ref.err" || s=$?
	sed "s|$REF/bin/$t|PROG|g" "$TMP/ref.raw" >"$TMP/ref.out"
	echo "$s" >"$TMP/ref.status"
}
ours() {
	t=$1
	[ "$t" = wmsetbg ] && t=setbg
	shift
	s=0
	(cd "$TMP/cwd" && HOME=$O "$BIN/waystep-$t" "$@") >"$TMP/ours.raw" 2>"$TMP/ours.err" || s=$?
	sed "s|$BIN/waystep-$t|PROG|g" "$TMP/ours.raw" >"$TMP/ours.out"
	echo "$s" >"$TMP/ours.status"
}
# both TOOL ARGS: the same command on each side.
both() {
	ref "$@"
	ours "$@"
}

fail=0
# same NAME REF_FILE OURS_FILE: the two files must be identical.
same() {
	if [ -e "$2" ] && [ -e "$3" ] && cmp -s "$2" "$3"; then
		echo "$1: ok"
	else
		echo "$1: DIFFERS"
		diff -u "$2" "$3" | head -n 40 || true
		fail=1
	fi
}
# outputs NAME: the last pair printed the same and exited the same.
outputs() {
	same "$1 (output)" "$TMP/ref.out" "$TMP/ours.out"
	same "$1 (status)" "$TMP/ref.status" "$TMP/ours.status"
}

# ---- fixtures ----

# A theme pack, put in both homes at ~/packs and once outside them.
mkdir -p "$TMP/fixtures/Test.themed" "$TMP/fixtures/abs"
cat >"$TMP/fixtures/Test.themed/style" <<'EOF'
{
  FTitleBack = (tpixmap, title.png, gray);
  UTitleBack = (dgradient, "#203040", "#405060");
  WorkspaceBack = (spixmap, back.jpg, black);
  WorkspaceSpecificBack = ((tvgradient, tile.png, red, blue), (solid, black));
  IconBack = (bitmap, icon.xbm, mask.xbm, white, black);
  MenuStyle = flat;
  WindowTitleFont = "-adobe-helvetica-bold-r-normal--12-120-75-75-p-70-iso8859-1";
  MenuTextFont = "-*-times-medium-i-normal-*-*-140-*-*-*-*-*-*";
  NormalCursor = (builtin, left_ptr);
}
EOF
for f in title.png back.jpg tile.png icon.xbm mask.xbm; do echo "$f" >"$TMP/fixtures/Test.themed/$f"; done
# A style with XLFD fonts and without the options newer styles have.
cat >"$TMP/fixtures/old.style" <<'EOF'
{
  FTitleBack = (vgradient, "#102030", "#a0b0c0");
  FTitleColor = "#ffffff";
  UTitleBack = (hgradient, white, black);
  IconTitleFont = "-misc-fixed-light-o-normal--*-*-*-*-c-*-iso8859-1";
  ClipTitleFont = "-b&h-lucida-heavy1-r-normal-*-10-*-*-*-*-*-*-*";
  LargeDisplayFont = "-*-*-bold-r-normal-*-12-*-*-*-*-*-*-*";
  MenuTitleFont = "Sans:bold:pixelsize=12";
}
EOF
cat >"$TMP/fixtures/custom.iconset" <<'EOF'
{
  xterm.XTerm = { Icon = "xterm.png"; };
  Logo.WMPanel = { Icon = "logo.png"; Omnipresent = YES; };
  NewApp = { Icon = "new.tiff"; };
  Bogus = "not a dictionary";
}
EOF
echo image >"$TMP/fixtures/abs/a.png"
echo image >"$TMP/fixtures/b.png"
cp -r "$TMP/fixtures/Test.themed" "$TMP/Out.themed"

# ---- setstyle ----

for f in "$SHARE"/Styles/*.style "$SHARE"/Themes/*.style "$TMP/fixtures/old.style"; do
	n=$(basename "$f")
	fresh
	unstyle
	both setstyle "$f"
	same "setstyle $n" "$RDEF/WindowMaker" "$ODEF/Settings"
done

fresh
# The ignored options keep their values on both sides.
unstyle FTitleBack MenuStyle ClipTitleFont WindowTitleFont MenuTitleFont MenuTextFont IconTitleFont LargeDisplayFont
both setstyle --no-fonts --no-cursors --ignore FTitleBack --ignore=MenuStyle "$SHARE/Themes/OpenStep.style"
same "setstyle --no-fonts --no-cursors --ignore" "$RDEF/WindowMaker" "$ODEF/Settings"

fresh
unstyle
mkdir -p "$R/packs" "$O/packs"
cp -r "$TMP/fixtures/Test.themed" "$R/packs/"
cp -r "$TMP/fixtures/Test.themed" "$O/packs/"
ref setstyle "$R/packs/Test.themed"
ours setstyle "$O/packs/Test.themed"
same "setstyle theme pack in HOME" "$RDEF/WindowMaker" "$ODEF/Settings"
both setstyle --no-cursors "$TMP/Out.themed"
same "setstyle theme pack outside HOME" "$RDEF/WindowMaker" "$ODEF/Settings"

both setstyle "$TMP/fixtures/missing.style"
same "setstyle missing file (status)" "$TMP/ref.status" "$TMP/ours.status"
both setstyle "$TMP/fixtures"
outputs "setstyle directory without a style"

# ---- wdwrite and wdread ----

fresh
both wdwrite WindowMaker WorkspaceBack '(solid, "#505075")'
both wdwrite WindowMaker IconPosition tr
both wdwrite WindowMaker PixmapPath '("~/pix", "/usr/share/pixmaps")'
both wdwrite WindowMaker FTitleBack '(tpixmap, b.png, gray)'
both wdwrite WindowMaker UTitleBack "(spixmap, \"$TMP/fixtures/abs/a.png\", black)"
both wdwrite WindowMaker IconBack '(bitmap, "~/pix/b.png", missing.xbm, white, black)'
same "wdwrite WindowMaker" "$RDEF/WindowMaker" "$ODEF/Settings"
both wdwrite NewDomain Key '{ a = (1, 2); "b c" = <0a0b>; }'
same "wdwrite new domain" "$RDEF/NewDomain" "$ODEF/NewDomain"
both wdwrite WMState Workspace 2
same "wdwrite WMState" "$RDEF/WMState" "$O/.local/state/waystep/State"
both wdwrite WindowMaker Bad '(a,'
same "wdwrite bad value (status)" "$TMP/ref.status" "$TMP/ours.status"
same "wdwrite bad value leaves the domain" "$RDEF/WindowMaker" "$ODEF/Settings"

both wdread WindowMaker WorkspaceBack
outputs "wdread WorkspaceBack"
both wdread WindowMaker PixmapPath
outputs "wdread PixmapPath"
both wdread NewDomain Key
outputs "wdread dictionary"
both wdread WindowMaker workspaceback
outputs "wdread wrong case"
both wdread NoSuchDomain Key
outputs "wdread missing domain"

# ---- getstyle ----

# The domain from wdwrite above, with images on PixmapPath (~/pix).
mkdir -p "$R/pix" "$O/pix"
cp "$TMP/fixtures/b.png" "$R/pix/"
cp "$TMP/fixtures/b.png" "$O/pix/"
unstyle IconBack
both setstyle --ignore IconBack "$TMP/fixtures/old.style"
same "setstyle before getstyle" "$RDEF/WindowMaker" "$ODEF/Settings"
both getstyle
outputs "getstyle"
both getstyle -t
outputs "getstyle -t"
# Window Maker 0.96 only writes files under ~/GNUstep/Defaults and
# ~/GNUstep/Library; waystep's tools write where they are told.
ref getstyle --theme "$R/GNUstep/Library/out.style"
ours getstyle --theme "$O/out.style"
same "getstyle --theme FILE" "$R/GNUstep/Library/out.style" "$O/out.style"

# A theme pack of images given by path and found on PixmapPath.
both wdwrite WindowMaker FTitleBack '(tpixmap, b.png, gray)'
both wdwrite WindowMaker UTitleBack "(spixmap, \"$TMP/fixtures/abs/a.png\", black)"
both wdwrite WindowMaker IconBack "(bitmap, \"$TMP/fixtures/abs/a.png\", b.png, white, black)"
both getstyle -p Saved
outputs "getstyle -p"
same "getstyle -p style" "$RTHEMES/Saved.themed/style" "$OTHEMES/Saved.themed/style"
if [ "$(ls "$RTHEMES/Saved.themed")" = "$(ls "$OTHEMES/Saved.themed")" ]; then
	echo "getstyle -p files: ok"
else
	echo "getstyle -p files: DIFFER: $(ls "$RTHEMES/Saved.themed" | tr '\n' ' ')/ $(ls "$OTHEMES/Saved.themed" | tr '\n' ' ')"
	fail=1
fi
for f in a.png b.png; do
	same "getstyle -p copies $f" "$RTHEMES/Saved.themed/$f" "$OTHEMES/Saved.themed/$f"
done
# A ~ path and a missing image: Window Maker copies neither and deletes
# the pack's images; waystep copies the ~ path and warns about the other.
both wdwrite WindowMaker IconBack '(bitmap, "~/pix/b.png", missing.xbm, white, black)'
both getstyle -p Tilde
same "getstyle -p with ~ and a missing image: style" "$RTHEMES/Tilde.themed/style" "$OTHEMES/Tilde.themed/style"
same "getstyle -p copies a ~ path (waystep only)" "$O/pix/b.png" "$OTHEMES/Tilde.themed/b.png"
both getstyle -p
outputs "getstyle -p without a name"

# ---- seticons and geticonset ----

fresh
both seticons "$SHARE/IconSets/Default.iconset"
same "seticons Default.iconset" "$RDEF/WMWindowAttributes" "$ODEF/WindowAttributes"
both seticons "$TMP/fixtures/custom.iconset"
same "seticons custom" "$RDEF/WMWindowAttributes" "$ODEF/WindowAttributes"
both geticonset
outputs "geticonset"
ref geticonset "$R/GNUstep/Library/saved.iconset"
ours geticonset "$O/saved.iconset"
same "geticonset FILE" "$R/GNUstep/Library/saved.iconset" "$O/saved.iconset"
both seticons "$TMP/fixtures/missing.iconset"
same "seticons missing file (status)" "$TMP/ref.status" "$TMP/ours.status"

# ---- wmsetbg and waystep-setbg ----

# The same commands run on each side in order, over one domain. The
# reference runs in a headless waystep's Xwayland, with its wdwrite on
# PATH, as wmsetbg -u runs it.
fresh
mkdir -p "$R/pix" "$O/pix"
cp "$TMP/fixtures/b.png" "$R/pix/"
cp "$TMP/fixtures/b.png" "$O/pix/"
ref wdwrite WindowMaker PixmapPath '("~/pix")'
ours wdwrite WindowMaker PixmapPath '("~/pix")'
cat >"$TMP/setbg-cases" <<EOF
-u -t b.png
-u -s $TMP/fixtures/abs/a.png -b black
-S -u -e notfound.png
--update-domain Other --maxscale b.png
-w 2 -p (solid,red)
-w 0 -p (dgradient,red,blue)
-u -p (solid,"#123456")
-u --fillscale -b white b.png
EOF
cat >"$TMP/ref-setbg.sh" <<EOF
#!/bin/sh
set -eu
cd '$TMP/cwd'
while read -r line; do
	set -f
	# shellcheck disable=SC2086
	HOME='$R' PATH='$REF/bin':\$PATH '$REF/bin/wmsetbg' \$line >/dev/null 2>&1 || echo "wmsetbg \$line: status \$?" >>'$TMP/ref-setbg.log'
	set +f
done <'$TMP/setbg-cases'
'$BIN/waystepctl' quit >/dev/null
EOF
chmod +x "$TMP/ref-setbg.sh"
mkdir "$TMP/xhome"
s=0
env HOME="$TMP/xhome" XDG_CONFIG_DIRS=/nonexistent timeout 60 "$BIN/waystep" --headless 640x480 --system-fontconfig \
	-s "exec '$TMP/ref-setbg.sh'" >"$ART/wtools-xwayland.log" 2>&1 || s=$?
[ $s -eq 0 ] || { echo "waystep for wmsetbg failed ($s)"; tail -n 20 "$ART/wtools-xwayland.log"; fail=1; }
[ ! -e "$TMP/ref-setbg.log" ] || cat "$TMP/ref-setbg.log"
while read -r line; do
	set -f
	# shellcheck disable=SC2086
	ours wmsetbg $line
	set +f
	[ "$(cat "$TMP/ours.status")" = 0 ] || echo "waystep-setbg $line: status $(cat "$TMP/ours.status")"
done <"$TMP/setbg-cases"
same "setbg WindowMaker" "$RDEF/WindowMaker" "$ODEF/Settings"
same "setbg --update-domain" "$RDEF/Other" "$ODEF/Other"

# ---- live: setstyle and setbg in a running waystep ----

# live NAME SETUP STEPS: runs waystep with a fresh HOME (its Settings
# the installed default), a window and the shell commands STEPS, after
# running SETUP in the home first.
live() {
	n=$1
	h=$TMP/live-$n
	rm -rf "${h:?}"
	mkdir -p "$h/.config/waystep"
	cp "$ROOT/zig-out/etc/waystep/Settings" "$h/.config/waystep/"
	(HOME=$h XDG_CONFIG_DIRS=/nonexistent PATH=$BIN:$PATH sh -c "$2")
	cat >"$TMP/live-$n.sh" <<EOF
#!/bin/sh
set -eu
PATH='$BIN':\$PATH
cap() { sleep 1.2; waystepctl capture '$ART/wtools-live-'"\$1"'.png' >/dev/null; }
$3
waystepctl quit >/dev/null
EOF
	chmod +x "$TMP/live-$n.sh"
	s=0
	env HOME="$h" XDG_CONFIG_DIRS=/nonexistent timeout 60 "$BIN/waystep" --headless 800x600 --system-fontconfig \
		--no-xwayland -s "exec '$ROOT/tools/wlsolid' -g 300x200 -t Untitled -c ffffff" \
		-s "exec '$TMP/live-$n.sh' >'$TMP/live-$n.log' 2>&1" >"$ART/wtools-live-$n.log" 2>&1 || s=$?
	[ $s -eq 0 ] || { echo "live $n: waystep failed ($s)"; cat "$TMP/live-$n.log"; fail=1; }
}
# pngsame NAME A B / pngdiffer NAME A B
pngsame() {
	if "$ROOT/tools/pngdiff" "$ART/wtools-live-$2.png" "$ART/wtools-live-$3.png" >"$TMP/pngdiff.out" 2>&1; then
		echo "$1: ok"
	else
		echo "$1: DIFFERS: $(head -n 1 "$TMP/pngdiff.out")"
		fail=1
	fi
}
pngdiffer() {
	if "$ROOT/tools/pngdiff" "$ART/wtools-live-$2.png" "$ART/wtools-live-$3.png" >/dev/null 2>&1; then
		echo "$1: SAME (nothing changed)"
		fail=1
	else
		echo "$1: ok"
	fi
}

THEME=$ROOT/zig-out/share/waystep/Themes/Pastel.style
BG='(solid, "#336699")'
live running "" "cap before
waystep-setstyle '$THEME'
cap style
waystep-setbg -u -p '$BG'
cap background"
live style "waystep-setstyle '$THEME'" "cap cold-style"
live both "waystep-setstyle '$THEME' && waystep-setbg -u -p '$BG'" "cap cold-both"
pngdiffer "live setstyle changes the screen" before style
pngsame "live setstyle matches a fresh start" style cold-style
pngdiffer "live setbg changes the screen" style background
pngsame "live setbg matches a fresh start" background cold-both

# ---- the installed menus run the tools ----

# The default root menu, by keyboard: Appearance is its ninth entry, and
# in it Background, Styles, Themes, Icon Sets, Save IconSet and Save
# Theme. The themes are Blau, Default, OpenStep, Pastel, SteelBlueSilk.
h=$TMP/menu
mkdir -p "$h"
cat >"$TMP/menu.sh" <<EOF
#!/bin/sh
set -eu
PATH='$BIN':\$PATH
k() { for key in "\$@"; do waystepctl key "\$key" >/dev/null; sleep 0.1; done; }
appearance() { k F12 Down Down Down Down Down Down Down Down Down Right; }
sleep 1
appearance; k Down Down Right Down Down Down Return
sleep 1
appearance; k Down Down Down Down Down Return
sleep 0.5; k m i n e Return
sleep 1
appearance; k Down Down Down Down Return
sleep 0.5; k s e t Return
sleep 1
appearance; k Right Right Return
sleep 1
waystepctl quit >/dev/null
EOF
chmod +x "$TMP/menu.sh"
s=0
env HOME="$h" XDG_CONFIG_DIRS=/nonexistent PATH="$BIN:$PATH" timeout 60 "$BIN/waystep" --headless 800x600 \
	--system-fontconfig --no-xwayland -s "exec '$TMP/menu.sh' >'$TMP/menu.log' 2>&1" >"$ART/wtools-menu.log" 2>&1 || s=$?
[ $s -eq 0 ] || { echo "menu: waystep failed ($s)"; cat "$TMP/menu.log"; fail=1; }
# check NAME COMMAND...: the command must succeed.
check() {
	n=$1
	shift
	if "$@" >/dev/null 2>&1; then echo "$n: ok"; else echo "$n: FAILED"; fail=1; fi
}
read_key() { HOME=$h "$BIN/waystep-wdread" Settings "$1"; }
PASTEL='(mhgradient, "#182c70", "#182c70", "#4969c7", "#79a2d0", "#a4dad0")'
check "menu Themes > Pastel" test "$(read_key FTitleBack)" = "$PASTEL"
check "menu Background > Solid > Black" test "$(read_key WorkspaceBack)" = "(solid, black)"
check "menu Save Theme" grep -q '"#a4dad0"' "$h/.local/share/waystep/Themes/mine.themed/style"
check "menu Save IconSet" grep -q 'Icon = ' "$h/.local/share/waystep/IconSets/set"

[ $fail -eq 0 ] && echo "wtools: all ok"
exit $fail
