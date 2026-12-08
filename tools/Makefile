CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

PROTO_DIR = $(shell pkg-config --variable=pkgdatadir wayland-protocols)
XDG_SHELL = $(PROTO_DIR)/stable/xdg-shell/xdg-shell.xml
XDG_DECO = $(PROTO_DIR)/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml
EXT_WS = $(PROTO_DIR)/staging/ext-workspace/ext-workspace-v1.xml

PROGS = pngdiff xcapture xsolid xinput wlsolid wlworkspaces xslidecap
GENERATED = xdg-shell-client-protocol.h xdg-shell-protocol.c \
	xdg-decoration-unstable-v1-client-protocol.h xdg-decoration-unstable-v1-protocol.c \
	ext-workspace-v1-client-protocol.h ext-workspace-v1-protocol.c

all: $(PROGS) nograb.so slowsleep.so

pngdiff: pngdiff.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs libpng)

xcapture: xcapture.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 libpng)

xsolid: xsolid.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11)

slowsleep.so: slowsleep.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< -ldl

xslidecap: xslidecap.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 libpng)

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

ext-workspace-v1-client-protocol.h: $(EXT_WS)
	wayland-scanner client-header $< $@
ext-workspace-v1-protocol.c: $(EXT_WS)
	wayland-scanner private-code $< $@

wlworkspaces: wlworkspaces.c ext-workspace-v1-client-protocol.h ext-workspace-v1-protocol.c
	$(CC) $(CFLAGS) -I. -o $@ wlworkspaces.c ext-workspace-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

wlsolid: wlsolid.c $(GENERATED)
	$(CC) $(CFLAGS) -I. -o $@ wlsolid.c xdg-shell-protocol.c xdg-decoration-unstable-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

clean:
	rm -f $(PROGS) nograb.so slowsleep.so $(GENERATED)

.PHONY: all clean
