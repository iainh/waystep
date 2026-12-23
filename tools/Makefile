CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

PROTO_DIR = $(shell pkg-config --variable=pkgdatadir wayland-protocols)
XDG_SHELL = $(PROTO_DIR)/stable/xdg-shell/xdg-shell.xml
XDG_DECO = $(PROTO_DIR)/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml
EXT_WS = $(PROTO_DIR)/staging/ext-workspace/ext-workspace-v1.xml
TOPLEVEL_ICON = $(PROTO_DIR)/staging/xdg-toplevel-icon/xdg-toplevel-icon-v1.xml
TEXT_INPUT = $(PROTO_DIR)/unstable/text-input/text-input-unstable-v3.xml
SYSTEM_BELL = $(PROTO_DIR)/staging/xdg-system-bell/xdg-system-bell-v1.xml
INPUT_METHOD = ../protocol/input-method-unstable-v2.xml
# wstk, which holds WayStep's own protocol: the release build.zig.zon
# pins, as zig build fetched it into ../zig-pkg (run zig build first),
# or WSTK=../../wstk for a checkout.
WSTK ?= ../zig-pkg/$(shell sed -n 's/.*\.hash = "\(wstk-[^"]*\)".*/\1/p' ../build.zig.zon)
SHORTCUTS_INHIBIT = $(PROTO_DIR)/unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml
XDG_FOREIGN = $(PROTO_DIR)/unstable/xdg-foreign/xdg-foreign-unstable-v2.xml
XDG_DIALOG = $(PROTO_DIR)/staging/xdg-dialog/xdg-dialog-v1.xml

PROGS = pngdiff xcapture xsolid xprimary xdockapp xtree xdndsend xinput xcursorname wlsolid wlworkspaces xslidecap wlproto wlime
GENERATED = xdg-shell-client-protocol.h xdg-shell-protocol.c \
	xdg-decoration-unstable-v1-client-protocol.h xdg-decoration-unstable-v1-protocol.c \
	ext-workspace-v1-client-protocol.h ext-workspace-v1-protocol.c \
	xdg-toplevel-icon-v1-client-protocol.h xdg-toplevel-icon-v1-protocol.c \
	text-input-unstable-v3-client-protocol.h text-input-unstable-v3-protocol.c \
	xdg-system-bell-v1-client-protocol.h xdg-system-bell-v1-protocol.c \
	input-method-unstable-v2-client-protocol.h input-method-unstable-v2-protocol.c \
	keyboard-shortcuts-inhibit-unstable-v1-client-protocol.h keyboard-shortcuts-inhibit-unstable-v1-protocol.c \
	xdg-foreign-unstable-v2-client-protocol.h xdg-foreign-unstable-v2-protocol.c \
	xdg-dialog-v1-client-protocol.h xdg-dialog-v1-protocol.c

# The protocols wlproto speaks, and each one's XML.
WLPROTO_NAMES = ext-session-lock-v1 ext-idle-notify-v1 idle-inhibit-unstable-v1 \
	wlr-layer-shell-unstable-v1 wlr-foreign-toplevel-management-unstable-v1 \
	wlr-output-management-unstable-v1 wlr-virtual-pointer-unstable-v1 \
	wlr-output-power-management-unstable-v1 wlr-gamma-control-unstable-v1 waystep-dock-v1
XML_ext-session-lock-v1 = $(PROTO_DIR)/staging/ext-session-lock/ext-session-lock-v1.xml
XML_ext-idle-notify-v1 = $(PROTO_DIR)/staging/ext-idle-notify/ext-idle-notify-v1.xml
XML_idle-inhibit-unstable-v1 = $(PROTO_DIR)/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml
XML_wlr-layer-shell-unstable-v1 = ../protocol/wlr-layer-shell-unstable-v1.xml
XML_wlr-foreign-toplevel-management-unstable-v1 = ../protocol/wlr-foreign-toplevel-management-unstable-v1.xml
XML_wlr-output-management-unstable-v1 = ../protocol/wlr-output-management-unstable-v1.xml
XML_wlr-virtual-pointer-unstable-v1 = ../protocol/wlr-virtual-pointer-unstable-v1.xml
XML_wlr-output-power-management-unstable-v1 = ../protocol/wlr-output-power-management-unstable-v1.xml
XML_wlr-gamma-control-unstable-v1 = ../protocol/wlr-gamma-control-unstable-v1.xml
XML_waystep-dock-v1 = $(WSTK)/protocol/waystep-dock-v1.xml
WLPROTO_GEN = $(foreach n,$(WLPROTO_NAMES),$(n)-client-protocol.h $(n)-protocol.c)

all: $(PROGS) nograb.so slowsleep.so animcap.so fakexinerama.so

pngdiff: pngdiff.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs libpng)

xcapture: xcapture.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 libpng)

xsolid: xsolid.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11)

xprimary: xprimary.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs xcb-randr xcb)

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

text-input-unstable-v3-client-protocol.h: $(TEXT_INPUT)
	wayland-scanner client-header $< $@
text-input-unstable-v3-protocol.c: $(TEXT_INPUT)
	wayland-scanner private-code $< $@
xdg-system-bell-v1-client-protocol.h: $(SYSTEM_BELL)
	wayland-scanner client-header $< $@
xdg-system-bell-v1-protocol.c: $(SYSTEM_BELL)
	wayland-scanner private-code $< $@
input-method-unstable-v2-client-protocol.h: $(INPUT_METHOD)
	wayland-scanner client-header $< $@
input-method-unstable-v2-protocol.c: $(INPUT_METHOD)
	wayland-scanner private-code $< $@
keyboard-shortcuts-inhibit-unstable-v1-client-protocol.h: $(SHORTCUTS_INHIBIT)
	wayland-scanner client-header $< $@
keyboard-shortcuts-inhibit-unstable-v1-protocol.c: $(SHORTCUTS_INHIBIT)
	wayland-scanner private-code $< $@
xdg-foreign-unstable-v2-client-protocol.h: $(XDG_FOREIGN)
	wayland-scanner client-header $< $@
xdg-foreign-unstable-v2-protocol.c: $(XDG_FOREIGN)
	wayland-scanner private-code $< $@
xdg-dialog-v1-client-protocol.h: $(XDG_DIALOG)
	wayland-scanner client-header $< $@
xdg-dialog-v1-protocol.c: $(XDG_DIALOG)
	wayland-scanner private-code $< $@

wlime: wlime.c $(GENERATED)
	$(CC) $(CFLAGS) -I. -o $@ wlime.c xdg-shell-protocol.c xdg-decoration-unstable-v1-protocol.c \
		text-input-unstable-v3-protocol.c xdg-system-bell-v1-protocol.c input-method-unstable-v2-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

wlworkspaces: wlworkspaces.c ext-workspace-v1-client-protocol.h ext-workspace-v1-protocol.c
	$(CC) $(CFLAGS) -I. -o $@ wlworkspaces.c ext-workspace-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

wlsolid: wlsolid.c $(GENERATED)
	$(CC) $(CFLAGS) -I. -o $@ wlsolid.c xdg-shell-protocol.c xdg-decoration-unstable-v1-protocol.c \
		xdg-toplevel-icon-v1-protocol.c keyboard-shortcuts-inhibit-unstable-v1-protocol.c \
		xdg-foreign-unstable-v2-protocol.c xdg-dialog-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

.SECONDEXPANSION:
$(foreach n,$(WLPROTO_NAMES),$(n)-client-protocol.h): %-client-protocol.h: $$(XML_$$*)
	wayland-scanner client-header $(XML_$*) $@
$(foreach n,$(WLPROTO_NAMES),$(n)-protocol.c): %-protocol.c: $$(XML_$$*)
	wayland-scanner private-code $(XML_$*) $@

wlproto: wlproto.c $(WLPROTO_GEN) xdg-shell-protocol.c xdg-toplevel-icon-v1-client-protocol.h xdg-toplevel-icon-v1-protocol.c \
		xdg-decoration-unstable-v1-client-protocol.h xdg-decoration-unstable-v1-protocol.c
	$(CC) $(CFLAGS) -I. -o $@ wlproto.c $(foreach n,$(WLPROTO_NAMES),$(n)-protocol.c) xdg-shell-protocol.c \
		xdg-toplevel-icon-v1-protocol.c xdg-decoration-unstable-v1-protocol.c \
		$$(pkg-config --cflags --libs wayland-client)

clean:
	rm -f $(PROGS) nograb.so slowsleep.so animcap.so fakexinerama.so $(GENERATED) $(WLPROTO_GEN)

.PHONY: all clean
