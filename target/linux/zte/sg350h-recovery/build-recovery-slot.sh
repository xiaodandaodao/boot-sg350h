#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Wrap a ZWRT SG350H initramfs.itb into a pure-FIT ZTE kernel slot image
# suitable for flashing at kernel0 (recovery slot, 32 MiB).
#
# Usage: build-recovery-slot.sh <initramfs.itb> <out-recovery-kernel0.bin> [version]

set -eu

if [ "$#" -lt 2 ]; then
	echo "usage: $0 <initramfs.itb> <out.bin> [version]" >&2
	exit 2
fi

ITB="$1"
OUT="$2"
VER="${3:-SG350H-REC-1}"

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TOP="$(CDPATH= cd -- "$SELF_DIR/../../../.." && pwd)"
MKFW="$TOP/target/linux/zte/mkfw/zte-onu-mkfw.py"

[ -f "$ITB" ] || { echo "error: input FIT not found: $ITB" >&2; exit 1; }
[ -f "$MKFW" ] || { echo "error: zte-onu-mkfw.py not found: $MKFW" >&2; exit 1; }

mkdir -p "$(dirname -- "$OUT")"
TS="$(date -u +%Y%m%d%H%M%S)"

# No -r/--rootfs: recovery slot carries kernel+initramfs only (rootfs size 0).
# kernel0 is 32 MiB, reserve 4 erase blocks (512 KiB) for NAND bad blocks.
python3 "$MKFW" "$ITB" "$OUT" \
	--slot-size 0x2000000 \
	--spare-blocks 4 \
	-e 0x20000 \
	-v "$VER" \
	-p "STAR SG350H RECOVERY" \
	-t "$TS"

ls -lh "$OUT"