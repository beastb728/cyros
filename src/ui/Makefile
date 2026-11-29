CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra
LDFLAGS ?=

cyros-ui: cyros-ui.c font.h
	$(CC) $(CFLAGS) -o $@ cyros-ui.c $(LDFLAGS)

clean:
	rm -f cyros-ui

.PHONY: clean
