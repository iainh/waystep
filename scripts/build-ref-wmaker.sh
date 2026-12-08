#!/bin/sh
# Builds the reference Window Maker 0.96.0 from .amp/in/ref/wmaker into
# deps/wmaker-prefix, out of tree in .amp/in/build/wmaker.
#
# Xft text without Pango, PNG/JPEG/XPM/WebP, Xinerama and RandR; no TIFF,
# ImageMagick or GIF, matching what waystep's raster port implements.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=$ROOT/.amp/in/ref/wmaker
BUILD=$ROOT/.amp/in/build/wmaker
PREFIX=$ROOT/deps/wmaker-prefix

[ -f "$SRC/configure.ac" ] || { echo "missing $SRC; clone wmaker-0.96.0 there" >&2; exit 2; }
[ -x "$SRC/configure" ] || (cd "$SRC" && ./autogen.sh)

mkdir -p "$BUILD"
cd "$BUILD"
# 0.96.0's util/Makefile.am lacks -I$(top_builddir)/WINGs, so out-of-tree
# builds cannot find the generated WINGs/WINGsP.h without this.
"$SRC/configure" --prefix="$PREFIX" \
	--enable-xinerama --enable-randr --enable-webp \
	--disable-tiff --disable-magick --disable-gif --disable-pango \
	CPPFLAGS="-I$BUILD/WINGs"
make -j"$(nproc)"
make install

if [ -f "$ROOT/tools/Makefile" ]; then
	make -C "$ROOT/tools"
fi
