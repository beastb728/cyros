#!/bin/sh
#
# make-keys.sh: create the ed25519 key pair that signs CyrOS updates.
#
#   keys/update.pem   private key: keep it secret, never commit it
#   keys/update.pub   public key: built into the image as
#                     /usr/share/cyros/update.pub
#
# The build creates a key pair automatically if there is none. Devices
# only accept bundles signed with the key their image was built with, so
# back up keys/update.pem.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIR="${1:-$ROOT/keys}"

if [ -f "$DIR/update.pem" ]; then
    echo "$DIR/update.pem already exists"
    exit 0
fi
mkdir -p "$DIR"
chmod 700 "$DIR"
( umask 077; openssl genpkey -algorithm ed25519 -out "$DIR/update.pem" )
openssl pkey -in "$DIR/update.pem" -pubout -out "$DIR/update.pub"
echo "Created $DIR/update.pem (private, keep it safe) and $DIR/update.pub"
