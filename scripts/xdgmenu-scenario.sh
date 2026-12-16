#!/bin/sh
# The root menu's Applications submenu generated from desktop entries,
# headless, with a fresh HOME and XDG_DATA_DIRS pointing at the fixtures
# in wstk's src/wm/xdgmenu-testdata (../wstk). waystep reads the
# installed default RootMenu (zig-out/etc/waystep), so this also checks
# that it uses XDG_MENU.
#
# Usage: scripts/xdgmenu-scenario.sh
#
# The keyboard opens the root menu with F12 and launches entries: Text
# Editor, then Quoting (whose Exec has quoted arguments, escapes and %%).
# Then a desktop file is added under ~/.local/share/applications, which
# did not exist, and a Hidden copy of browser.desktop hides the system's;
# reopening the menu must show the change, and launching the new entry
# must work. The fixtures' Exec runs xdgmark, a script that appends its
# arguments to ~/launched, which must then match the expected lines.
# Writes .amp/in/artifacts/xdgmenu-{first,refreshed}.png and waystep's log
# as xdgmenu.log. Exits 0 when everything matched.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl
[ -x "$ROOT/zig-out/bin/waystep" ] && [ -x "$CTL" ] || { echo "missing zig-out/bin; run zig build" >&2; exit 2; }
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/xdgmenu.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
mkdir "$TMP/home" "$TMP/bin"

cat >"$TMP/bin/xdgmark" <<'EOF'
#!/bin/sh
set -eu
for a in "$@"; do printf '[%s]' "$a"; done >>"$HOME/launched"
echo >>"$HOME/launched"
EOF
chmod +x "$TMP/bin/xdgmark"

cat >"$TMP/added.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Added Later
Exec=xdgmark added %U
Categories=Game;
EOF

# The root menu: Info, Run..., Terminal, Web Browser, File Manager, Workspaces,
# Applications. Its groups: Accessories, Development, Games, Internet,
# Multimedia, System, Other.
cat >"$TMP/steps.sh" <<EOF
#!/bin/sh
set -eu
C='$CTL'
k() { for key in "\$@"; do "\$C" key "\$key" >/dev/null; sleep 0.1; done; }
apps() { k F12 Down Down Down Down Down Down Down Right; }
sleep 1
# Accessories opens first: Shell Tool, then Text Editor.
apps
sleep 0.3
"\$C" capture '$ART/xdgmenu-first.png' >/dev/null
k Right Down Return
sleep 0.5
# Other is the last group: Codes App, then Quoting.
apps
k Up Right Down Return
sleep 0.5
mkdir -p "\$HOME/.local/share/applications"
cp '$TMP/added.desktop' "\$HOME/.local/share/applications/added.desktop"
printf '[Desktop Entry]\nHidden=true\n' >"\$HOME/.local/share/applications/browser.desktop"
sleep 0.2
# Games: Added Later comes before Vendor Game.
apps
k Down Down
sleep 0.3
"\$C" capture '$ART/xdgmenu-refreshed.png' >/dev/null
k Right Return
sleep 0.5
"\$C" quit >/dev/null
EOF
chmod +x "$TMP/steps.sh"

rm -f "$ART/xdgmenu-first.png" "$ART/xdgmenu-refreshed.png"
status=0
ours_home "$TMP/home"
env -u DISPLAY -u XDG_DATA_HOME -u XDG_CURRENT_DESKTOP HOME="$TMP/home" \
	XDG_DATA_DIRS="$ROOT/../wstk/src/wm/xdgmenu-testdata" PATH="$TMP/bin:$PATH" \
	timeout 60 "$ROOT/zig-out/bin/waystep" --headless 1024x768 --system-fontconfig --no-xwayland \
	-s "exec '$TMP/steps.sh' >'$TMP/steps.log' 2>&1" >"$TMP/waystep.log" 2>&1 || status=$?
cp "$TMP/waystep.log" "$ART/xdgmenu.log"
if [ $status -ne 0 ]; then
	tail -n 20 "$TMP/waystep.log" >&2
	cat "$TMP/steps.log" >&2 2>/dev/null || true
	echo "waystep failed" >&2
	exit 2
fi

cat >"$TMP/expected" <<'EOF'
[editor]
[quoting][a b][say "hi"][$HOME][back\slash][100%][it's]
[added]
EOF
if ! diff -u "$TMP/expected" "$TMP/home/launched"; then
	echo "xdgmenu: launched commands differ" >&2
	exit 1
fi
echo "xdgmenu: ok"
