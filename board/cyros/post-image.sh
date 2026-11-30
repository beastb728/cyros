#!/bin/sh
# CyrOS post-image: assemble the A/B disk image (output/images/disk.img)
# and write start-qemu.sh.
set -eu

BOARD_DIR="$(cd "$(dirname "$0")" && pwd)"
MKE2FS="${HOST_DIR}/sbin/mke2fs"

# Boot partition: GRUB's config and a fresh environment block.
STAGE="${BUILD_DIR}/cyros-bootpart"
rm -rf "$STAGE"
mkdir -p "$STAGE/boot/grub"
cp "$BOARD_DIR/grub.cfg" "$STAGE/boot/grub/grub.cfg"
{
    echo "# GRUB Environment Block"
    echo "slot=A"
} > "$STAGE/boot/grub/grubenv"
SIZE=$(wc -c < "$STAGE/boot/grub/grubenv")
head -c $((1024 - SIZE)) /dev/zero | tr '\0' '#' >> "$STAGE/boot/grub/grubenv"
rm -f "${BINARIES_DIR}/boot.ext2"
"$MKE2FS" -q -t ext2 -L cyrosboot -d "$STAGE" "${BINARIES_DIR}/boot.ext2" 16M

# Data partition: empty; cyros-data fills it on first boot.
rm -f "${BINARIES_DIR}/data.ext4"
"$MKE2FS" -q -t ext4 -L cyrosdata "${BINARIES_DIR}/data.ext4" "${CYROS_DATA_SIZE:-128M}"

# GRUB's first stage, for the MBR
cp -f "${TARGET_DIR}/lib/grub/i386-pc/boot.img" "${BINARIES_DIR}/boot.img" 2>/dev/null ||
    cp -f "${HOST_DIR}/lib/grub/i386-pc/boot.img" "${BINARIES_DIR}/boot.img"

support/scripts/genimage.sh -c "$BOARD_DIR/genimage.cfg"

cat > "${BINARIES_DIR}/start-qemu.sh" <<'SCRIPT'
#!/bin/sh
# Boot the CyrOS disk image in QEMU. --serial-only runs in this terminal.
# Changes persist in disk.img; delete it and rebuild to start fresh.
IMAGES="$(cd "$(dirname "$0")" && pwd)"
DISPLAY_ARGS="-serial stdio"
if [ "$1" = "--serial-only" ] || [ "$1" = "serial-only" ]; then
    DISPLAY_ARGS="-nographic"
    shift
fi
HOST_BIN="$IMAGES/../host/bin"
[ -x "$HOST_BIN/qemu-system-x86_64" ] && PATH="$HOST_BIN:$PATH"
exec qemu-system-x86_64 -M pc -m 512 -smp 2 \
    -drive file="$IMAGES/disk.img",if=virtio,format=raw \
    -audiodev none,id=snd0 -device intel-hda -device hda-duplex,audiodev=snd0 \
    -net nic,model=virtio -net user $DISPLAY_ARGS "$@"
SCRIPT
chmod +x "${BINARIES_DIR}/start-qemu.sh"
