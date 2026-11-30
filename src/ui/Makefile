CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra
LDFLAGS ?=

all: cyros-ui cyros-keyd

cyros-ui: cyros-ui.c font.h
	$(CC) $(CFLAGS) -o $@ cyros-ui.c $(LDFLAGS)

cyros-keyd: cyros-keyd.c
	$(CC) $(CFLAGS) -o $@ cyros-keyd.c $(LDFLAGS)

clean:
	rm -f cyros-ui cyros-keyd

.PHONY: all clean
