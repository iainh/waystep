# Sourced by the comparison scripts: where each side keeps the files that
# seed scripts (HOME_SETUP, RELOAD_SETUP and the like) write.
#
#   WM_CONFIG  the WindowMaker, WMWindowAttributes and WMRootMenu domains
#   WM_STATE   the WMState domain
#   WM_CACHE   the icon cache (CachedPixmaps)
#   WM_WDWRITE the wdwrite that writes into WM_CONFIG
#
# The reference wmaker keeps all of them under ~/GNUstep; waystep uses the
# XDG directories under its HOME. Seeds write Window Maker's domain names
# for both sides: waystep and its tools rename those files to Settings,
# WindowAttributes, RootMenu and State when they start, so a script that
# reads waystep's files afterwards uses the new names.

# ref_home HOME: the reference's directories, as NAME=VALUE words.
ref_home() {
	echo "WM_CONFIG=$1/GNUstep/Defaults WM_STATE=$1/GNUstep/Defaults WM_CACHE=$1/GNUstep/Library/WindowMaker/CachedPixmaps WM_WDWRITE=$ROOT/deps/wmaker-prefix/bin/wdwrite"
}

# ours_home HOME: exports waystep's directories under HOME and drops the
# caller's XDG directories, so waystep and the seed scripts only touch HOME.
ours_home() {
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent
	export WM_CONFIG="$1/.config/waystep" WM_STATE="$1/.local/state/waystep" WM_CACHE="$1/.cache/waystep/CachedPixmaps"
	export WM_WDWRITE="$ROOT/zig-out/bin/waystep-wdwrite"
}
