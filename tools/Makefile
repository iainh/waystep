CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

PROTO_DIR = $(shell pkg-config --variable=pkgdatadir wayland-protocols)
XDG_SHELL = $(PROTO_DIR)/stable/xdg-shell/xdg-shell.xml
XDG_DECO = $(PROTO_DIR)/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml

PROGS = pngdiff xcapture xsolid xinput wlsolid wlproto
GENERATED = xdg-shell-client-protocol.h xdg-shell-protocol.c \
	xdg-decoration-unstable-v1-client-protocol.h xdg-decoration-unstable-v1-protocol.c

# The protocols wlproto speaks, and each one's XML.
WLPROTO_NAMES = ext-session-lock-v1 ext-idle-notify-v1 idle-inhibit-unstable-v1 \
	wlr-layer-shell-unstable-v1 wlr-foreign-toplevel-management-unstable-v1 \
	wlr-output-management-unstable-v1 wlr-virtual-pointer-unstable-v1
XML_ext-session-lock-v1 = $(PROTO_DIR)/staging/ext-session-lock/ext-session-lock-v1.xml
XML_ext-idle-notify-v1 = $(PROTO_DIR)/staging/ext-idle-notify/ext-idle-notify-v1.xml
XML_idle-inhibit-unstable-v1 = $(PROTO_DIR)/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml
XML_wlr-layer-shell-unstable-v1 = ../protocol/wlr-layer-shell-unstable-v1.xml
XML_wlr-foreign-toplevel-management-unstable-v1 = ../protocol/wlr-foreign-toplevel-management-unstable-v1.xml
XML_wlr-output-management-unstable-v1 = ../protocol/wlr-output-management-unstable-v1.xml
XML_wlr-virtual-pointer-unstable-v1 = ../protocol/wlr-virtual-pointer-unstable-v1.xml
WLPROTO_GEN = $(foreach n,$(WLPROTO_NAMES),$(n)-client-protocol.h $(n)-protocol.c)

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

$(foreach n,$(WLPROTO_NAMES),$(n)-client-protocol.h): %-client-protocol.h:
	wayland-scanner client-header $(XML_$*) $@
$(foreach n,$(WLPROTO_NAMES),$(n)-protocol.c): %-protocol.c:
	wayland-scanner private-code $(XML_$*) $@

wlproto: wlproto.c $(WLPROTO_GEN) xdg-shell-protocol.c
	$(CC) $(CFLAGS) -I. -o $@ wlproto.c $(foreach n,$(WLPROTO_NAMES),$(n)-protocol.c) xdg-shell-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

clean:
	rm -f $(PROGS) nograb.so $(GENERATED) $(WLPROTO_GEN)

.PHONY: all clean
