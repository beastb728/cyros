#!/bin/sh
#
# make-bundle.sh [OUTPUT_DIR]
#
# Build a CyrOS update bundle from the overlay (and the cyros-ui binary
# from the Buildroot output, when it has been built). The bundle is a tar
# holding:
#
#   manifest        VERSION=..., BUILT=..., FILES=<count>
#   payload.tar.gz  the files, with paths relative to /
#   payload.sha256  checksum of payload.tar.gz
#
# Files the user edits (cyros.conf, library.conf, game-profiles.conf,
# default_profile, mode) are left out so an update never overwrites them.
# Install on the device with: cyros-update install <bundle>
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OVERLAY="$ROOT/board/cyros/overlay"
OUT="${1:-$ROOT/output}"
VERSION=$(cat "$OVERLAY/etc/cyros/version")
UI_BIN="${CYROS_UI_BIN:-$ROOT/buildroot/output/target/usr/bin/cyros-ui}"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/root" "$OUT"

(cd "$OVERLAY" && find . -type f \
    ! -path ./etc/cyros/cyros.conf \
    ! -path ./etc/cyros/library.conf \
    ! -path ./etc/cyros/game-profiles.conf \
    ! -path ./etc/cyros/default_profile \
    ! -path ./etc/cyros/mode \
    ! -name '*.swp' -print) | while read -r f; do
    mkdir -p "$STAGE/root/$(dirname "$f")"
    cp -p "$OVERLAY/$f" "$STAGE/root/$f"
done
if [ -x "$UI_BIN" ]; then
    mkdir -p "$STAGE/root/usr/bin"
    cp -p "$UI_BIN" "$STAGE/root/usr/bin/cyros-ui"
fi

COUNT=$(cd "$STAGE/root" && find . -type f | wc -l)
(cd "$STAGE/root" && tar cf - .) | gzip -9 > "$STAGE/payload.tar.gz"
(cd "$STAGE" && sha256sum payload.tar.gz > payload.sha256)
{
    echo "VERSION=$VERSION"
    echo "BUILT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "FILES=$COUNT"
} > "$STAGE/manifest"

BUNDLE="$OUT/cyros-update-$VERSION.tar"
(cd "$STAGE" && tar cf "$BUNDLE" manifest payload.tar.gz payload.sha256)
echo "$BUNDLE"
echo "sha256: $(sha256sum "$BUNDLE" | cut -d' ' -f1)"
