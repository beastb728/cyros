#!/bin/sh
# Write output/images/start-qemu.sh for the CyrOS image.
set -e

cat > "${BINARIES_DIR}/start-qemu.sh" <<'SCRIPT'
#!/bin/sh
# Boot CyrOS in QEMU. Pass --serial-only to run in this terminal only.
IMAGES="$(dirname "$0")"
EXTRA="-serial stdio"
if [ "$1" = "--serial-only" ] || [ "$1" = "serial-only" ]; then
    EXTRA="-nographic"
    shift
fi
HOST_BIN="$IMAGES/../host/bin"
[ -x "$HOST_BIN/qemu-system-x86_64" ] && PATH="$HOST_BIN:$PATH"
exec qemu-system-x86_64 -M pc -m 512 -smp 2 \
    -kernel "$IMAGES/bzImage" \
    -drive file="$IMAGES/rootfs.ext2",if=virtio,format=raw \
    -append "rootwait root=/dev/vda console=tty1 console=ttyS0" \
    -net nic,model=virtio -net user $EXTRA "$@"
SCRIPT
chmod +x "${BINARIES_DIR}/start-qemu.sh"
