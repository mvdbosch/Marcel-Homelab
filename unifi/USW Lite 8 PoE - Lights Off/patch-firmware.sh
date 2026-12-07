#!/bin/sh
# USW-Lite-8-PoE / RTL8238B: generate the proven LED-off image locally.
# BusyBox ash; no Bash, Python, or additional binaries required.
set -eu
export LC_ALL=C
umask 077

INPUT=${1:-/lib/firmware/pse_fw}
OUTPUT=${2:-/tmp/pse_fw_led_off}
SIZE=22096
STOCK_SHA=9a46c519300de6d39e2feaa1897136a5837b0d3ae8bb529d7c3d0af0d4c9dfb3
PATCH_SHA=b1bf7378c0255ff8c74ba54c600ceb71cd7a0bed37457fc7bb7eda74ae0c084a

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
sha256() {
    local s
    s=$(sha256sum < "$1") || return 1
    printf '%s\n' "${s%% *}"
}

[ "$#" -le 2 ] || die "Usage: $0 [input [output]]"
[ -f "$INPUT" ] || die "Stock firmware missing: $INPUT"
[ "$(wc -c < "$INPUT")" -eq "$SIZE" ] || die 'Wrong stock size'
[ "$(sha256 "$INPUT")" = "$STOCK_SHA" ] || die 'Unsupported stock SHA256'

# Never overwrite an existing file, including the original or a symlink.
if [ -e "$OUTPUT" ] || [ -L "$OUTPUT" ]; then
    if [ -f "$OUTPUT" ] && [ ! -L "$OUTPUT" ] &&
       [ "$(sha256 "$OUTPUT")" = "$PATCH_SHA" ]; then
        printf 'SUCCESS: existing validated image: %s\n' "$OUTPUT"
        exit 0
    fi
    die "Unexpected existing output: $OUTPUT"
fi

TMP=$(mktemp "${OUTPUT}.tmp.XXXXXX") || die 'mktemp failed'
trap 'rm -f "$TMP"' 0
trap 'exit 1' HUP INT TERM
cp "$INPUT" "$TMP" || die 'Copy failed'
[ "$(sha256 "$TMP")" = "$STOCK_SHA" ] || die 'Copy hash mismatch'

# File offset 0x487c: MIPS16 li v1,255 -> li v1,0.
printf '\000' | dd of="$TMP" bs=1 seek=18556 conv=notrunc 2>/dev/null || die 'LED patch failed'
# File offset 0x564c: little-endian checksum 0x5B9E72A2.
printf '\242\162\236\133' | dd of="$TMP" bs=1 seek=22092 conv=notrunc 2>/dev/null || die 'Checksum patch failed'

[ "$(wc -c < "$TMP")" -eq "$SIZE" ] || die 'Patched size mismatch'
[ "$(sha256 "$TMP")" = "$PATCH_SHA" ] || die 'Patched SHA256 mismatch'
# Atomic publication without replacing an existing path (same filesystem).
ln "$TMP" "$OUTPUT" || die 'Cannot publish image (destination exists or filesystem unsupported)'
printf 'SUCCESS: %s\nSHA256: %s\n' "$OUTPUT" "$PATCH_SHA"
