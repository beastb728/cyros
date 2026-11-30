#!/bin/sh
# CyrOS post-build:
#  - the built-in display (tty1) logs in automatically, since a handheld
#    has no keyboard for a login prompt; the serial console keeps its
#    normal login
#  - /data exists as the mount point for the data partition
#  - the update signing public key goes into the image
set -eu

EXT="${BR2_EXTERNAL_CYROS_PATH:-$(cd "$(dirname "$0")/../.." && pwd)}"

INITTAB="${TARGET_DIR}/etc/inittab"
if [ -e "$INITTAB" ]; then
    sed -i '/^tty1::/d' "$INITTAB"
    sed -i '/GENERIC_SERIAL/a\
tty1::respawn:/sbin/getty -L -n -l /usr/lib/cyros/autologin 0 tty1 linux # CyrOS display' "$INITTAB"
fi

mkdir -p "${TARGET_DIR}/data"

# Update signing: cyros-update only accepts bundles signed with the key
# matching this public key. A key pair is created on the first build;
# keys/ is not in git, so back up keys/update.pem.
KEYS="${CYROS_KEYS_DIR:-$EXT/keys}"
if [ ! -f "$KEYS/update.pem" ]; then
    sh "$EXT/scripts/make-keys.sh" "$KEYS"
fi
mkdir -p "${TARGET_DIR}/usr/share/cyros"
cp "$KEYS/update.pub" "${TARGET_DIR}/usr/share/cyros/update.pub"
