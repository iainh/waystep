#!/bin/sh
set -eu
# Compare native menu, Clip and titlebar pixels with a second output at
# another scale. Requires tools/wlsolid, Python 3 and Pillow.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ "${1:-}" = --inner ]; then
    [ "$HOME" = "${CHROME_TMP:?}" ] || exit 2
    trap 'waystepctl quit >/dev/null' EXIT
    ctl() { waystepctl "$@" >/dev/null; }
    ctl motion 300 120
    ctl button 3 press
    sleep 0.35
    ctl capture "$HOME/menu.png"
    ctl button 3 release
    ctl motion 700 400
    ctl button 1 click
    "$ROOT/tools/wlsolid" -g 320x180 -t 'Mixed DPI' >/dev/null 2>&1 &
    sleep 1
    drag() {
        target=$1
        set -- $(waystepctl wm geometry)
        ctl motion "$(($1 + 100))" "$(($2 + 10))"
        ctl button 1 press
        for step in 1 2 3 4; do
            sleep 0.05
            ctl motion "$(($1 + 100 + (target - $1) * step / 4))" "$(($2 + 10 + (200 - $2) * step / 4))"
        done
        sleep 0.05
        ctl button 1 release
        sleep 0.4
        waystepctl wm geometry >"$HOME/$target.txt"
        ctl capture "$HOME/$target.png"
    }
    drag 1500
    drag 300
    if [ "$2" = mixed ]; then
        # Change the smaller scale without changing the maximum, then
        # remove the second head and return to the fractional grid.
        change() {
            waystep-wdwrite WindowMaker OutputLayout "$2"
            for i in $(seq 1 50); do
                sleep 0.1
                waystepctl output | grep -q "$3" && break
            done
            waystepctl output | grep -q "$3"
            waystepctl wm geometry >"$HOME/$1.txt"
            ctl capture "$HOME/$1.png"
        }
        change resized '{ "HEADLESS-1" = { Scale = 2; }; }' 'HEADLESS-1 0,0 900x675 2'
        change single '{ "HEADLESS-1" = { Scale = 1.5; }; "HEADLESS-2" = { Enabled = NO; }; }' 'HEADLESS-2 0,0 0x0'
    fi
    exit 0
fi

[ -x "$ROOT/zig-out/bin/waystep" ] && [ -x "$ROOT/tools/wlsolid" ] || {
    echo 'Run zig build and make -C tools wlsolid first' >&2
    exit 2
}
mkdir -p "$ROOT/.amp/in"
TMP=$(mktemp -d "$ROOT/.amp/in/chrome.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
run() {
    dir=$(mktemp -d "$TMP/$1.XXXXXX")
    env -i HOME="$dir" CHROME_TMP="$dir" XDG_RUNTIME_DIR="$dir" LANG=C.UTF-8 WLR_RENDERER=pixman \
        PATH="$ROOT/zig-out/bin:/usr/bin:/bin" timeout 15 waystep --headless "1200x900@$2,1200x900@$3" \
        --no-xwayland --system-fontconfig -s "exec sh '$ROOT/scripts/chrome-scale-test.sh' --inner $1" >"$dir/log" 2>&1 || { cat "$dir/log"; exit 1; }
}
run fractional 1.5 1.5
run integer 2 2
run mixed 1.5 2
python3 - "$TMP" <<'PY'
import sys
from pathlib import Path
from PIL import Image, ImageChops

root = Path(sys.argv[1])
def crop(case, name, rect):
    folder = next(root.glob(case + '.*'))
    image = Image.open(folder / (name + '.png')).convert('RGB')
    if name != 'menu':
        x, y, w, h = map(int, (folder / (name + '.txt')).read_text().split()[:4])
        assert (w, h) == (320, 180), (case, name, w, h)
        if name.isdigit():
            assert (x, y) == (int(name), 200), (case, name, x, y)
        rect = (x, y, x + w, y + 20)
    scale = 2 if case == 'integer' or name in ('1500', 'resized') else 1.5
    box = tuple(round(p * scale) for p in rect)
    if case != 'mixed' or scale == 2 or name == 'single':
        return image.crop(box)
    # Capture expands the 150% head to 200% by duplicating pixels. Read
    # the centre of each original pixel, without filtering the result.
    l, t, r, b = box
    out = Image.new('RGB', (r-l, b-t))
    out.putdata([image.getpixel(((4*x+2)//3, (4*y+2)//3)) for y in range(t,b) for x in range(l,r)])
    return out

for label, name, rect in [('menu', 'menu', (236,114,368,350)), ('Clip', 'menu', (0,0,64,64)),
                          ('drag to 200%', '1500', None), ('drag back to 150%', '300', None),
                          ('scale change', 'resized', None), ('output removal', 'single', None)]:
    ref = crop('integer' if name in ('1500', 'resized') else 'fractional',
               '300' if name in ('resized', 'single') else name, rect)
    actual = crop('mixed', name, rect)
    assert ref.getcolors(10) is None, label + ' missing'
    assert ref.size == actual.size and not ImageChops.difference(ref, actual).getbbox(), label
    print('ok  ', label)
PY
