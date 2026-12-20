#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Build the stage-2 zxboot injection blobs (assembly -> flat binary + symbol map)
# for all supported boards: sg350h and sk-d840n.
#
# Requires an AArch64-capable clang on the host. The resulting blobs are
# committed under target/linux/zte/sg350h-recovery/ so normal firmware builds
# do not need a cross toolchain just to assemble them.
#
# Usage: build-zxboot-patch.sh [out-dir]

set -eu

SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
OUT_DIR="${1:-$SELF_DIR}"
TMP_OBJ="$(mktemp "${TMPDIR:-/tmp}/zxboot_stage2.XXXXXX.o")"
trap 'rm -f "$TMP_OBJ"' EXIT

CLANG="${CLANG:-clang}"
command -v "$CLANG" >/dev/null 2>&1 || {
	echo "error: $CLANG not found (need AArch64-capable clang)" >&2
	exit 1
}

build_one() {
	board="$1"
	src="$2"
	bin="$3"
	map="$4"

	"$CLANG" -target aarch64-none-elf -c "$SELF_DIR/$src" -o "$TMP_OBJ"
	python3 "$SELF_DIR/zxboot_patch.py" build-blob --board "$board" "$TMP_OBJ" \
		"$OUT_DIR/$bin" "$OUT_DIR/$map"
}

build_one sg350h zxboot_stage2.S zxboot_stage2.bin zxboot_stage2.json
build_one sk-d840n zxboot_stage2_sk-d840n.S \
	zxboot_stage2_sk-d840n.bin zxboot_stage2_sk-d840n.json