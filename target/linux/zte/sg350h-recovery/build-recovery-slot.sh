#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Wrap a ZWRT ZX279133 initramfs.itb into a pure-FIT ZTE kernel-slot image
# suitable for flashing at kernel0 (SG350H recovery slot) or ubiconcat0
# (SK-D840N recovery slot), 32 MiB on both boards.
#
# Usage: build-recovery-slot.sh <initramfs.itb> <out-recovery-slot.bin> [version] [board]

set -eu

BOARD_DEFAULT="sg350h"
if [ "$#" -lt 2 ]; then
	echo "usage: $0 <initramfs.itb> <out.bin> [version] [board]" >&2
	exit 2
fi

ITB="$1"
OUT="$2"
BOARD="${4:-$BOARD_DEFAULT}"

case "$BOARD" in
sg350h)
	VER_DEFAULT="SG350H-REC-1"
	PRODUCT="STAR SG350H RECOVERY"
	;;
sk-d840n)
	VER_DEFAULT="SKD840N-REC-1"
	PRODUCT="SKYWORTH SK-D840N RECOVERY"
	;;
*)
	echo "error: unknown board '$BOARD' (expected sg350h or sk-d840n)" >&2
	exit 2
	;;
esac

VER="${3:-$VER_DEFAULT}"

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TOP="$(CDPATH= cd -- "$SELF_DIR/../../../.." && pwd)"
MKFW="$TOP/target/linux/zte/mkfw/zte-onu-mkfw.py"

[ -f "$ITB" ] || { echo "error: input FIT not found: $ITB" >&2; exit 1; }
[ -f "$MKFW" ] || { echo "error: zte-onu-mkfw.py not found: $MKFW" >&2; exit 1; }

mkdir -p "$(dirname -- "$OUT")"
TS="$(date -u +%Y%m%d%H%M%S)"

# No -r/--rootfs: recovery slot carries kernel+initramfs only (rootfs size 0).
# Both boards use a 32 MiB slot, reserve 4 erase blocks (512 KiB) for bad blocks.
python3 "$MKFW" "$ITB" "$OUT" \
	--slot-size 0x2000000 \
	--spare-blocks 4 \
	-e 0x20000 \
	-v "$VER" \
	-p "$PRODUCT" \
	-t "$TS"

ls -lh "$OUT"