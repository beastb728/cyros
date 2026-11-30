#!/bin/sh
#
# make-bundle.sh [--system] [OUTPUT_DIR]
#
# Build a CyrOS update bundle, for `cyros-update install` on the device.
#
#   (default)  files bundle: the CyrOS scripts and launcher from the
#              overlay, laid over the running system
#   --system   system bundle: the whole root filesystem image, written to
#              the inactive A/B slot
#
# A bundle is a tar holding a manifest, the payload, "checksums" (sha256
# of every other file) and, when a signing key exists, "checksums.sig"
# (an ed25519 signature of checksums). The key is keys/update.pem, or
# $CYROS_SIGNING_KEY; scripts/make-keys.sh creates one, and the build
# puts the matching public key into the image so the device only accepts
# bundles you signed.
#
# Files bundles leave out /etc/cyros and /etc/wpa_supplicant.conf, so an
# update never overwrites your settings.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OVERLAY="$ROOT/board/cyros/overlay"
TYPE=files
if [ "${1:-}" = "--system" ]; then
    TYPE=system
    shift
fi
OUT="${1:-$ROOT/output}"
VERSION=$(cat "$OVERLAY/usr/share/cyros/version")
UI_DIR="${CYROS_UI_DIR:-$ROOT/buildroot/output/target/usr/bin}"
IMAGE="${CYROS_IMAGE:-$ROOT/buildroot/output/images/rootfs.ext2}"
KEY="${CYROS_SIGNING_KEY:-$ROOT/keys/update.pem}"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/b" "$OUT"

if [ "$TYPE" = files ]; then
    mkdir -p "$STAGE/root"
    (cd "$OVERLAY" && find . -type f \
        ! -path './etc/cyros/*' \
        ! -path ./etc/wpa_supplicant.conf \
        ! -name '*.swp' -print) | while read -r f; do
        mkdir -p "$STAGE/root/$(dirname "$f")"
        cp -p "$OVERLAY/$f" "$STAGE/root/$f"
    done
    for bin in cyros-ui cyros-keyd; do
        if [ -x "$UI_DIR/$bin" ]; then
            mkdir -p "$STAGE/root/usr/bin"
            cp -p "$UI_DIR/$bin" "$STAGE/root/usr/bin/$bin"
        fi
    done
    COUNT=$(cd "$STAGE/root" && find . -type f | wc -l)
    (cd "$STAGE/root" && tar cf - .) | gzip -9 > "$STAGE/b/payload.tar.gz"
    # payload.sha256 keeps bundles installable by CyrOS 0.4
    (cd "$STAGE/b" && sha256sum payload.tar.gz > payload.sha256)
    {
        echo "TYPE=files"
        echo "VERSION=$VERSION"
        echo "BUILT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        echo "FILES=$COUNT"
    } > "$STAGE/b/manifest"
    PAYLOAD="payload.tar.gz payload.sha256"
    NAME="cyros-update-$VERSION.tar"
else
    [ -f "$IMAGE" ] || { echo "make-bundle: no root filesystem image at $IMAGE (run make first)" >&2; exit 1; }
    SIZE=$(wc -c < "$IMAGE")
    IMAGE_SHA=$(sha256sum "$IMAGE" | cut -d' ' -f1)
    gzip -9 -c "$IMAGE" > "$STAGE/b/rootfs.ext2.gz"
    {
        echo "TYPE=system"
        echo "VERSION=$VERSION"
        echo "BUILT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
        echo "IMAGE_SIZE=$SIZE"
        echo "IMAGE_SHA256=$IMAGE_SHA"
    } > "$STAGE/b/manifest"
    PAYLOAD="rootfs.ext2.gz"
    NAME="cyros-system-$VERSION.tar"
fi

(cd "$STAGE/b" && sha256sum manifest $PAYLOAD > checksums)
SIGNED=no
if [ -f "$KEY" ]; then
    openssl pkeyutl -sign -inkey "$KEY" -rawin -in "$STAGE/b/checksums" -out "$STAGE/b/checksums.sig"
    SIGNED=yes
fi

BUNDLE="$OUT/$NAME"
# shellcheck disable=SC2086
(cd "$STAGE/b" && tar cf "$BUNDLE" manifest $PAYLOAD checksums $( [ "$SIGNED" = yes ] && echo checksums.sig ))
echo "$BUNDLE"
echo "sha256: $(sha256sum "$BUNDLE" | cut -d' ' -f1)"
echo "signed: $SIGNED"
