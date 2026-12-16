#!/bin/sh
# The default applications, headless, with a fresh HOME: the installed
# root menu's Terminal, Web Browser and File Manager entries, a
# Terminal=true entry of the Applications menu, and the installed
# State's Dock terminal tile must run what the HOME chose, through
# waystep-default.
#
# Usage: scripts/defaults-scenario.sh
#
# The HOME has a mimeapps.list naming stub desktop entries for
# x-scheme-handler/https and inode/directory, and an xdg-terminals.list;
# $TERMINAL names a stub terminal. Stub programs on PATH append their
# name and arguments to ~/launched. First run, without xdg-terminal-exec:
# Terminal, Web Browser, File Manager, Applications > System > Top, and
# a double-click on the Dock's terminal tile; then an xdg-terminal-exec
# stub (which reports the first entry of xdg-terminals.list) is put on
# PATH and Terminal must run it. Second run: a user menu saved as
# WMRootMenu, its name before the rename to RootMenu, whose Control+t
# entry runs xterm must be renamed and still run xterm (after the menu
# is first opened, which loads its shortcuts). Writes waystep's logs as
# .amp/in/artifacts/defaults-*.log and a capture of the first run's root
# menu as defaults-menu.png. Exits 0
# when ~/launched matched each time.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/scripts/homes.sh"
ART=$ROOT/.amp/in/artifacts
CTL=$ROOT/zig-out/bin/waystepctl
[ -x "$ROOT/zig-out/bin/waystep" ] && [ -x "$CTL" ] && [ -x "$ROOT/zig-out/bin/waystep-default" ] ||
	{ echo "missing zig-out/bin; run zig build" >&2; exit 2; }
mkdir -p "$ART"
TMP=$(mktemp -d "$ROOT/.amp/in/defaults.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
mkdir "$TMP/bin" "$TMP/later"

# mark: appends [its name][each argument] to ~/launched.
cat >"$TMP/bin/mark" <<'EOF'
#!/bin/sh
set -eu
printf '[%s]' "$(basename "$0")" >>"$HOME/launched"
for a in "$@"; do printf '[%s]' "$a"; done >>"$HOME/launched"
echo >>"$HOME/launched"
EOF
chmod +x "$TMP/bin/mark"
for name in myterm web fm xterm; do ln -s mark "$TMP/bin/$name"; done

# xdg-terminal-exec: reports the terminal xdg-terminals.list chose.
cat >"$TMP/later/xdg-terminal-exec" <<'EOF'
#!/bin/sh
set -eu
choice=$(grep -v '^#' "$HOME/.config/xdg-terminals.list" | head -n 1)
printf '[xdg-terminal-exec:%s]' "$choice" >>"$HOME/launched"
for a in "$@"; do printf '[%s]' "$a"; done >>"$HOME/launched"
echo >>"$HOME/launched"
EOF
chmod +x "$TMP/later/xdg-terminal-exec"

# home NAME: a HOME with the default applications chosen.
home() {
	h=$TMP/$1
	mkdir -p "$h/.config" "$h/.local/share/applications"
	cat >"$h/.config/mimeapps.list" <<'EOF'
[Default Applications]
x-scheme-handler/https=missing.desktop;stub-web.desktop
inode/directory=stub-fm.desktop
EOF
	printf '# chosen terminal\nstub-term.desktop\n' >"$h/.config/xdg-terminals.list"
	printf '[Desktop Entry]\nType=Application\nName=Stub Web\nExec=web %%u\nNoDisplay=true\n' \
		>"$h/.local/share/applications/stub-web.desktop"
	printf '[Desktop Entry]\nType=Application\nName=Stub FM\nExec=fm %%F\nNoDisplay=true\n' \
		>"$h/.local/share/applications/stub-fm.desktop"
}

# run NAME STEPS: waystep on HOME $TMP/NAME running the steps file.
run() {
	status=0
	(
		ours_home "$TMP/$1"
		env -u DISPLAY -u XDG_DATA_HOME -u XDG_CURRENT_DESKTOP HOME="$TMP/$1" TERMINAL=myterm \
			XDG_DATA_DIRS="$ROOT/../wstk/src/wm/xdgmenu-testdata" PATH="$TMP/bin:$ROOT/zig-out/bin:$PATH" \
			timeout 60 "$ROOT/zig-out/bin/waystep" --headless 1024x768 --system-fontconfig --no-xwayland \
			-s "exec '$2' >'$TMP/$1-steps.log' 2>&1" >"$TMP/$1.log" 2>&1
	) || status=$?
	cp "$TMP/$1.log" "$ART/defaults-$1.log"
	if [ $status -ne 0 ]; then
		tail -n 20 "$TMP/$1.log" >&2
		cat "$TMP/$1-steps.log" >&2 2>/dev/null || true
		echo "defaults: waystep failed in $1" >&2
		exit 2
	fi
}

# expect NAME: compares $TMP/NAME/launched with the text on stdin.
fail=0
expect() {
	cat >"$TMP/$1.expected"
	touch "$TMP/$1/launched"
	if ! diff -u "$TMP/$1.expected" "$TMP/$1/launched"; then
		echo "defaults: $1 launched other commands" >&2
		fail=1
	fi
}

# The installed root menu: Info, Run..., Terminal, Web Browser, File
# Manager, Workspaces, Applications. The Applications groups from the
# fixtures: Accessories, Development, Games, Internet, Multimedia,
# System (Top first), Other. The Dock's terminal tile is the second,
# below the logo at the top left.
home fresh
# First start does not copy the global State, so the installed one is
# put in place to get the default Dock.
mkdir -p "$TMP/fresh/.local/state/waystep"
cp "$ROOT/zig-out/etc/waystep/State" "$TMP/fresh/.local/state/waystep/State"
cat >"$TMP/fresh.sh" <<EOF
#!/bin/sh
set -eu
C='$CTL'
k() { for key in "\$@"; do "\$C" key "\$key" >/dev/null; sleep 0.1; done; }
sleep 1
k F12 Down Down Down
sleep 0.3
"\$C" capture '$ART/defaults-menu.png' >/dev/null
k Return
sleep 0.5
k F12 Down Down Down Down Return
sleep 0.5
k F12 Down Down Down Down Down Return
sleep 0.5
k F12 Down Down Down Down Down Down Down Right Down Down Down Down Down Right Return
sleep 0.5
"\$C" capture '$ART/defaults-dock.png' >/dev/null
"\$C" motion 32 96 >/dev/null
"\$C" button 1 click >/dev/null
"\$C" button 1 click >/dev/null
sleep 0.5
cp '$TMP/later/xdg-terminal-exec' '$TMP/bin/xdg-terminal-exec'
k F12 Down Down Down Return
sleep 0.5
"\$C" quit >/dev/null
EOF
chmod +x "$TMP/fresh.sh"
rm -f "$ART/defaults-menu.png"
run fresh "$TMP/fresh.sh"
rm -f "$TMP/bin/xdg-terminal-exec"
expect fresh <<'EOF'
[myterm]
[web]
[fm]
[myterm][-e][top][-d][2]
[myterm]
[xdg-terminal-exec:stub-term.desktop]
EOF

# A menu from before the rename that names xterm still runs xterm.
home old
mkdir -p "$TMP/old/.config/waystep"
cat >"$TMP/old/.config/waystep/WMRootMenu" <<'EOF'
("Old", ("XTerm", SHORTCUT, "Control+t", EXEC, "xterm -sb"), ("Exit", EXIT, QUICK))
EOF
cat >"$TMP/old.sh" <<EOF
#!/bin/sh
set -eu
C='$CTL'
sleep 1
"\$C" capture '$ART/defaults-old.png' >/dev/null
"\$C" key F12 >/dev/null
sleep 0.2
"\$C" key Escape >/dev/null
sleep 0.2
"\$C" mods ctrl >/dev/null
"\$C" key t >/dev/null
"\$C" mods none >/dev/null
sleep 0.5
"\$C" quit >/dev/null
EOF
chmod +x "$TMP/old.sh"
run old "$TMP/old.sh"
expect old <<'EOF'
[xterm][-sb]
EOF
if [ -e "$TMP/old/.config/waystep/WMRootMenu" ] || [ ! -f "$TMP/old/.config/waystep/RootMenu" ]; then
	echo "defaults: WMRootMenu was not renamed to RootMenu" >&2
	fail=1
fi

[ $fail -eq 0 ] || exit 1
echo "defaults: ok"
