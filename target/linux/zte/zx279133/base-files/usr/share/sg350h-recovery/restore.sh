#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Verify / apply a recovery backup package built by backup.sh.
#
# Usage:
#   restore.sh --verify <package.tar.gz>    # read-only, prints JSON on stdout
#   restore.sh --apply  <package.tar.gz> [--with-boot]
#
# --apply always restores the recovery slot. The boot partition is only written
# with --with-boot, only from an initramfs, and never for erase block 0 (the
# BootROM header + BTL stay untouched). Progress goes to stdout so the CGI can
# tee it into the web log.

set -u

. /usr/share/sg350h-recovery/common.sh

MODE=""
PKG=""
WITH_BOOT=0

while [ "$#" -gt 0 ]; do
	case "$1" in
	--verify) MODE=verify; PKG="$2"; shift 2 ;;
	--apply) MODE=apply; PKG="$2"; shift 2 ;;
	--with-boot) WITH_BOOT=1; shift ;;
	-h|--help) sed -n '2,16p' "$0"; exit 0 ;;
	*) echo "restore.sh: unknown argument $1" >&2; exit 2 ;;
	esac
done
[ -n "$MODE" ] && [ -n "$PKG" ] || { sed -n '2,16p' "$0"; exit 2; }
[ -f "$PKG" ] || { echo "restore.sh: package not found: $PKG" >&2; exit 1; }

fail() {
	echo "restore.sh: $*" >&2
	[ "$MODE" = verify ] && printf '{"ok":false,"error":"%s"}\n' "$(sg350h_json_escape "$*")"
	exit 1
}

BOARD="$(sg350h_board_id 2>/dev/null)" || fail "unsupported board"
BOARD_LABEL="$(sg350h_board_label)"
WORK="$SG350H_RECOVERY_TMP/restore-work"
BOOT_SIZE_BYTES=2097152
BLOCK=131072

rm -rf "$WORK"
mkdir -p "$WORK" || exit 1

tar -xzf "$PKG" -C "$WORK" 2>/dev/null || fail "cannot unpack package"

# The archive holds a single top-level directory.
SRC=""
for d in "$WORK"/*; do
	[ -d "$d" ] || continue
	[ -z "$SRC" ] || fail "unexpected package layout"
	SRC="$d"
done
[ -n "$SRC" ] || fail "empty package"

PKG_BOARD="$(cat "$SRC/board" 2>/dev/null | tr -d ' \r\n')"
[ -n "$PKG_BOARD" ] || fail "package has no board marker"
[ "$PKG_BOARD" = "$BOARD" ] || fail "package is for $PKG_BOARD, this device is $BOARD"

[ -f "$SRC/boot.bin" ] || fail "boot.bin missing"
[ -f "$SRC/recovery.bin" ] || fail "recovery.bin missing"
[ -f "$SRC/SHA256SUMS" ] || fail "SHA256SUMS missing"

BOOT_SZ="$(wc -c < "$SRC/boot.bin" | tr -d ' ')"
[ "$BOOT_SZ" = "$BOOT_SIZE_BYTES" ] || fail "boot.bin is $BOOT_SZ bytes, expected $BOOT_SIZE_BYTES"

# boot.bin must still be a ZXIC boot image.
[ "$(od -An -v -tx1 -j 128 -N 8 "$SRC/boot.bin" 2>/dev/null | tr -d ' \n')" = "303030315a584943" ] \
	|| fail "boot.bin has no ZXIC BootROM magic"

BOOT_VER_OFF=$(($(sg350h_boot_ver_off)))
BOOT_VER_LEN=$(($(sg350h_boot_ver_len)))
BOOT_VER="$(dd if="$SRC/boot.bin" bs=1 skip="$BOOT_VER_OFF" count="$BOOT_VER_LEN" 2>/dev/null)"
WANT_VER="$(sg350h_boot_version)"

# recovery.bin must carry a FIT image with a valid vendor header.
[ "$(od -An -v -tx1 -j $((0x1e0)) -N 4 "$SRC/recovery.bin" 2>/dev/null | tr -d ' \n')" = "d00dfeed" ] \
	|| fail "recovery.bin is not a FIT image"
HDR_CRC="$(sg350h_crc32 "$SRC/recovery.bin" $((0x14)) $((0xfc)))"
STORED_CRC="$(sg350h_u32le_hex "$SRC/recovery.bin" $((0x110)))"
[ "$HDR_CRC" = "$STORED_CRC" ] || fail "recovery.bin vendor header CRC32 mismatch"

REC_SZ="$(wc -c < "$SRC/recovery.bin" | tr -d ' ')"
REC_CAP="$(sg350h_mtd_attr recovery size 2>/dev/null)"
[ -n "$REC_CAP" ] || fail "recovery partition missing (boot the new DTS initramfs first)"
[ "$REC_SZ" -le "$REC_CAP" ] || fail "recovery.bin ($REC_SZ) exceeds partition ($REC_CAP)"

( cd "$SRC" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ) || fail "payload checksum mismatch (SHA256SUMS)"
[ -f "$SRC/config.tar.gz" ] && HAS_CONFIG=1 || HAS_CONFIG=0

if [ "$MODE" = verify ]; then
	printf '{"ok":true,"board":"%s","board_name":"%s","boot":{"size":%s,"version":"%s","patched":%s},"recovery":{"size":%s,"size_human":"%s"},"config":%s,"with_boot_allowed":%s}\n' \
		"$BOARD" "$(sg350h_json_escape "$(sg350h_board_name)")" \
		"$BOOT_SZ" "$(sg350h_json_escape "$BOOT_VER")" \
		"$([ "$BOOT_VER" = "$WANT_VER" ] && echo true || echo false)" \
		"$REC_SZ" "$(sg350h_human_size "$REC_SZ")" \
		"$([ "$HAS_CONFIG" = 1 ] && echo true || echo false)" \
		"$(sg350h_is_initramfs && echo true || echo false)"
	exit 0
fi

# --- apply ---------------------------------------------------------------
echo "=== restore $(sg350h_board_name) ==="
echo "package: $PKG"
echo "boot.bin: $BOOT_SZ bytes, zxboot version '$BOOT_VER'"
echo "recovery.bin: $REC_SZ bytes"

if [ "$WITH_BOOT" = 1 ]; then
	sg350h_is_initramfs || {
		echo "ERROR: refusing to rewrite the boot partition from a normal boot"
		exit 1
	}
fi

REC_DEV="$(sg350h_mtd_dev recovery)" || { echo "ERROR: recovery partition missing"; exit 1; }

# 1) recovery slot
echo "erasing recovery partition ..."
flash_erase "$REC_DEV" 0 0 >/dev/null 2>&1 || { echo "ERROR: erase failed"; exit 1; }
echo "writing recovery slot ..."
nandwrite -p "$REC_DEV" "$SRC/recovery.bin" >/dev/null 2>&1 || { echo "ERROR: write failed"; exit 1; }
sync
echo "verifying recovery slot ..."
dd if="$REC_DEV" of="$WORK/rec.read" bs=131072 count=$((REC_SZ / 131072)) 2>/dev/null
REST=$((REC_SZ % 131072))
if [ "$REST" -gt 0 ]; then
	dd if="$REC_DEV" of="$WORK/rec.tail" bs=131072 skip=$((REC_SZ / 131072)) count=1 2>/dev/null
	dd if="$WORK/rec.tail" bs=1 count="$REST" >> "$WORK/rec.read" 2>/dev/null
	rm -f "$WORK/rec.tail"
fi
if [ "$(sha256sum "$WORK/rec.read" | awk '{ print $1 }')" != "$(sha256sum "$SRC/recovery.bin" | awk '{ print $1 }')" ]; then
	echo "ERROR: recovery read-back mismatch"
	exit 1
fi
echo "recovery slot verified"

# 2) optional boot partition (blocks 1..15, block 0 keeps BTL untouched)
if [ "$WITH_BOOT" = 1 ]; then
	BOOT_DEV="$(sg350h_mtd_dev boot)" || { echo "ERROR: boot partition missing"; exit 1; }
	echo "WARNING: rewriting boot erase blocks 1-15; DO NOT cut power!"
	blk=1
	while [ "$blk" -le 15 ]; do
		off=$((blk * BLOCK))
		dd if="$SRC/boot.bin" of="$WORK/b.bin" bs="$BLOCK" skip="$blk" count=1 2>/dev/null || { echo "ERROR: read backup block $blk"; exit 1; }
		echo "  block $blk @ $(printf '0x%x' "$off")"
		flash_erase "$BOOT_DEV" "$off" 1 >/dev/null 2>&1 || { echo "ERROR: erase block $blk failed"; exit 1; }
		nandwrite -p -s "$off" "$BOOT_DEV" "$WORK/b.bin" >/dev/null 2>&1 || { echo "ERROR: write block $blk failed (do not reboot; re-run restore)"; exit 1; }
		blk=$((blk + 1))
	done
	sync
	echo "verifying boot blocks 1-15 ..."
	dd if="$BOOT_DEV" of="$WORK/boot.read" bs="$BLOCK" skip=1 count=15 2>/dev/null
	dd if="$SRC/boot.bin" of="$WORK/boot.want" bs="$BLOCK" skip=1 count=15 2>/dev/null
	if [ "$(sha256sum "$WORK/boot.read" | awk '{ print $1 }')" != "$(sha256sum "$WORK/boot.want" | awk '{ print $1 }')" ]; then
		echo "ERROR: boot read-back mismatch"
		exit 1
	fi
	echo "boot partition verified"
fi

# 3) reset the boot counter so the restored system gets a clean start
if sg350h_bootmeta_clear; then
	echo "bootmeta cleared (tries=0)"
else
	echo "WARNING: could not clear bootmeta"
fi

rm -rf "$WORK"
sync
echo "=== restore completed successfully ==="
exit 0
