CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

PROTO_DIR = $(shell pkg-config --variable=pkgdatadir wayland-protocols)
XDG_SHELL = $(PROTO_DIR)/stable/xdg-shell/xdg-shell.xml
XDG_DECO = $(PROTO_DIR)/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml
EXT_WS = $(PROTO_DIR)/staging/ext-workspace/ext-workspace-v1.xml
TOPLEVEL_ICON = $(PROTO_DIR)/staging/xdg-toplevel-icon/xdg-toplevel-icon-v1.xml

PROGS = pngdiff xcapture xsolid xdockapp xtree xdndsend xinput xcursorname wlsolid wlworkspaces xslidecap wlproto
GENERATED = xdg-shell-client-protocol.h xdg-shell-protocol.c \
	xdg-decoration-unstable-v1-client-protocol.h xdg-decoration-unstable-v1-protocol.c \
	ext-workspace-v1-client-protocol.h ext-workspace-v1-protocol.c \
	xdg-toplevel-icon-v1-client-protocol.h xdg-toplevel-icon-v1-protocol.c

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

all: $(PROGS) nograb.so slowsleep.so animcap.so fakexinerama.so

pngdiff: pngdiff.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs libpng)

xcapture: xcapture.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 libpng)

xsolid: xsolid.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11)

xdndsend: xdndsend.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11)

xtree: xtree.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11)

xdockapp: xdockapp.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11)

slowsleep.so: slowsleep.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< -ldl

animcap.so: animcap.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< -ldl $$(pkg-config --cflags --libs x11 libpng)

xslidecap: xslidecap.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 libpng)

nograb.so: nograb.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< $$(pkg-config --cflags --libs x11)

fakexinerama.so: fakexinerama.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< $$(pkg-config --cflags x11)

xcursorname: xcursorname.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 xfixes)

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

xdg-toplevel-icon-v1-client-protocol.h: $(TOPLEVEL_ICON)
	wayland-scanner client-header $< $@
xdg-toplevel-icon-v1-protocol.c: $(TOPLEVEL_ICON)
	wayland-scanner private-code $< $@

wlworkspaces: wlworkspaces.c ext-workspace-v1-client-protocol.h ext-workspace-v1-protocol.c
	$(CC) $(CFLAGS) -I. -o $@ wlworkspaces.c ext-workspace-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

wlsolid: wlsolid.c $(GENERATED)
	$(CC) $(CFLAGS) -I. -o $@ wlsolid.c xdg-shell-protocol.c xdg-decoration-unstable-v1-protocol.c \
		xdg-toplevel-icon-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

$(foreach n,$(WLPROTO_NAMES),$(n)-client-protocol.h): %-client-protocol.h:
	wayland-scanner client-header $(XML_$*) $@
$(foreach n,$(WLPROTO_NAMES),$(n)-protocol.c): %-protocol.c:
	wayland-scanner private-code $(XML_$*) $@

wlproto: wlproto.c $(WLPROTO_GEN) xdg-shell-protocol.c
	$(CC) $(CFLAGS) -I. -o $@ wlproto.c $(foreach n,$(WLPROTO_NAMES),$(n)-protocol.c) xdg-shell-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

clean:
	rm -f $(PROGS) nograb.so slowsleep.so animcap.so fakexinerama.so $(GENERATED) $(WLPROTO_GEN)

.PHONY: all clean
