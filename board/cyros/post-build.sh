#!/bin/sh
# CyrOS post-build: the built-in display (tty1) logs in automatically,
# since a handheld has no keyboard for a login prompt. The serial
# console keeps its normal login.
set -eu

INITTAB="${TARGET_DIR}/etc/inittab"
[ -e "$INITTAB" ] || exit 0
sed -i '/^tty1::/d' "$INITTAB"
sed -i '/GENERIC_SERIAL/a\
tty1::respawn:/sbin/getty -L -n -l /usr/lib/cyros/autologin 0 tty1 linux # CyrOS display' "$INITTAB"
