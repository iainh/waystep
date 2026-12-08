CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

PROGS = pngdiff xcapture

all: $(PROGS)

pngdiff: pngdiff.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs libpng)

xcapture: xcapture.c
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs x11 libpng)

clean:
	rm -f $(PROGS)

.PHONY: all clean
