#!/bin/sh
# Compares mldsa65.py with OpenSSL 3.5 or later, byte for byte, on 20 keys and messages.
#   OPENSSL=/opt/homebrew/bin/openssl test/oracle/mldsa65_check.sh
set -eu
openssl=${OPENSSL:-openssl}
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
hex() { od -An -v -tx1 "$1" | tr -d ' \n'; }
for i in $(seq 1 20); do
  seed=$(printf 'seed %s' "$i" | "$openssl" dgst -sha256 -r | cut -c1-64)
  printf 'message %s' "$i" | "$openssl" dgst -sha256 -binary > "$tmp/msg"
  "$openssl" genpkey -algorithm ML-DSA-65 -pkeyopt "hexseed:$seed" -out "$tmp/key"
  "$openssl" pkey -in "$tmp/key" -pubout -outform DER | tail -c 1952 > "$tmp/pk"
  "$openssl" pkeyutl -sign -rawin -inkey "$tmp/key" -in "$tmp/msg" -pkeyopt deterministic:1 -out "$tmp/sig"
  [ "0x$(hex "$tmp/pk")$(hex "$tmp/sig")" = "$(python3 "$here/mldsa65.py" sign "0x$seed" "0x$(hex "$tmp/msg")")" ] ||
    { echo "case $i differs"; exit 1; }
done
echo "20 of 20 match OpenSSL"
