#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Build the stage-2 zxboot injection blob (assembly -> flat binary + symbol map).
#
# Requires an AArch64-capable clang on the host. The resulting blob is committed
# under target/linux/zte/sg350h-recovery/ so normal firmware builds do not need
# a cross toolchain just to assemble it.
#
# Usage: build-zxboot-patch.sh [out-dir]

set -eu

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OUT_DIR="${1:-$SELF_DIR}"
SRC="$SELF_DIR/zxboot_stage2.S"
OBJ="$(mktemp "${TMPDIR:-/tmp}/zxboot_stage2.XXXXXX.o")"
trap 'rm -f "$OBJ"' EXIT

CLANG="${CLANG:-clang}"
command -v "$CLANG" >/dev/null 2>&1 || {
	echo "error: $CLANG not found (need AArch64-capable clang)" >&2
	exit 1
}

"$CLANG" -target aarch64-none-elf -c "$SRC" -o "$OBJ"
python3 "$SELF_DIR/zxboot_patch.py" build-blob "$OBJ" \
	"$OUT_DIR/zxboot_stage2.bin" "$OUT_DIR/zxboot_stage2.json"
