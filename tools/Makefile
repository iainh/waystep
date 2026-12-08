CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

PROTO_DIR = $(shell pkg-config --variable=pkgdatadir wayland-protocols)
XDG_SHELL = $(PROTO_DIR)/stable/xdg-shell/xdg-shell.xml
XDG_DECO = $(PROTO_DIR)/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml

PROGS = pngdiff xcapture xsolid xinput wlsolid
GENERATED = xdg-shell-client-protocol.h xdg-shell-protocol.c \
	xdg-decoration-unstable-v1-client-protocol.h xdg-decoration-unstable-v1-protocol.c

all: $(PROGS) nograb.so

pngdiff: pngdiff.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs libpng)

xcapture: xcapture.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 libpng)

xsolid: xsolid.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11)

nograb.so: nograb.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< $$(pkg-config --cflags --libs x11)

xinput: xinput.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 xtst)

xdg-shell-client-protocol.h: $(XDG_SHELL)
	wayland-scanner client-header $< $@
xdg-shell-protocol.c: $(XDG_SHELL)
	wayland-scanner private-code $< $@
xdg-decoration-unstable-v1-client-protocol.h: $(XDG_DECO)
	wayland-scanner client-header $< $@
xdg-decoration-unstable-v1-protocol.c: $(XDG_DECO)
	wayland-scanner private-code $< $@

wlsolid: wlsolid.c $(GENERATED)
	$(CC) $(CFLAGS) -I. -o $@ wlsolid.c xdg-shell-protocol.c xdg-decoration-unstable-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

clean:
	rm -f $(PROGS) nograb.so $(GENERATED)

.PHONY: all clean
