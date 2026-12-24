#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Build a recovery backup package for ZX279133 boards (SG350H / SK-D840N).
#
# The package contains everything needed to put a device back the way it was
# without a serial cable:
#
#   board            plain-text board id (sg350h / sk-d840n)
#   mtd.txt          /proc/mtd of the machine the backup came from
#   boot.bin         2 MiB raw boot partition (BTL + patched zxboot + env + meta)
#   recovery.bin     recovery slot image, trimmed to its real size
#   config.tar.gz    optional "sysupgrade -b" config bundle (normal boot only)
#   SHA256SUMS       sha256sum -c compatible manifest of the payload files
#   manifest.json    human/machine readable summary
#
# Usage: backup.sh [--with-config] [--out DIR]
# Prints the package path on stdout; progress goes to stderr.

set -u

. /usr/share/sg350h-recovery/common.sh

WITH_CONFIG=0
OUT_DIR=""
while [ "$#" -gt 0 ]; do
	case "$1" in
	--with-config) WITH_CONFIG=1; shift ;;
	--out) OUT_DIR="$2"; shift 2 ;;
	-h|--help) sed -n '2,20p' "$0"; exit 0 ;;
	*) echo "backup.sh: unknown argument $1" >&2; exit 2 ;;
	esac
done

BOARD="$(sg350h_board_id 2>/dev/null)" || {
	echo "backup.sh: unsupported board" >&2
	exit 1
}
BOARD_LABEL="$(sg350h_board_label)"
BOARD_NAME="$(sg350h_board_name)"

BOOT_DEV="$(sg350h_mtd_dev boot)" || { echo "backup.sh: boot partition missing" >&2; exit 1; }
REC_DEV="$(sg350h_mtd_dev recovery)" || { echo "backup.sh: recovery partition missing" >&2; exit 1; }

TS="$(date -u +%Y%m%d-%H%M%S)"
NAME="sg350h-backup-$BOARD-$TS"
OUT_DIR="${OUT_DIR:-$SG350H_RECOVERY_TMP}"
WORK="$OUT_DIR/$NAME"
PKG="$OUT_DIR/$NAME.tar.gz"

rm -rf "$WORK"
mkdir -p "$WORK" || exit 1

say() { echo "$*" >&2; }

# --- boot partition ------------------------------------------------------
say "reading boot partition ($BOOT_DEV) ..."
dd if="$BOOT_DEV" of="$WORK/boot.bin" bs=131072 count=16 2>/dev/null || {
	echo "backup.sh: failed to read boot partition" >&2
	exit 1
}
[ "$(wc -c < "$WORK/boot.bin" | tr -d ' ')" = "2097152" ] || {
	echo "backup.sh: unexpected boot partition size" >&2
	exit 1
}

# --- recovery slot (trim to the real image length) -----------------------
sg350h_slot_info "$REC_DEV" || {
	echo "backup.sh: failed to read recovery partition header" >&2
	exit 1
}
USED="${SLOT_USED:-0}"
if [ "$SLOT_FIT" != 1 ] || [ "$USED" -lt 4096 ]; then
	echo "backup.sh: no valid FIT image in recovery partition" >&2
	exit 1
fi
say "reading recovery slot ($(sg350h_human_size "$USED")) ..."
FULL=$((USED / 131072))
REST=$((USED % 131072))
: > "$WORK/recovery.bin"
if [ "$FULL" -gt 0 ]; then
	dd if="$REC_DEV" of="$WORK/recovery.bin" bs=131072 count="$FULL" 2>/dev/null || exit 1
fi
if [ "$REST" -gt 0 ]; then
	dd if="$REC_DEV" of="$WORK/rec.tail" bs=131072 skip="$FULL" count=1 2>/dev/null || exit 1
	dd if="$WORK/rec.tail" bs=1 count="$REST" >> "$WORK/recovery.bin" 2>/dev/null || exit 1
	rm -f "$WORK/rec.tail"
fi
GOT="$(wc -c < "$WORK/recovery.bin" | tr -d ' ')"
[ "$GOT" = "$USED" ] || {
	echo "backup.sh: recovery read short ($GOT/$USED)" >&2
	exit 1
}

cp /proc/mtd "$WORK/mtd.txt" 2>/dev/null || :
echo "$BOARD" > "$WORK/board"

# --- optional configuration bundle --------------------------------------
if [ "$WITH_CONFIG" = 1 ]; then
	if sg350h_is_initramfs; then
		say "skipping config backup: overlay is not mounted in recovery mode"
	else
		say "collecting configuration (sysupgrade -b) ..."
		if /sbin/sysupgrade -b "$WORK/config.tar.gz" >/dev/null 2>&1 && [ -s "$WORK/config.tar.gz" ]; then
			say "configuration included"
		else
			rm -f "$WORK/config.tar.gz"
			say "warning: sysupgrade -b failed; package will not contain configuration"
		fi
	fi
fi

# --- checksums + manifest -----------------------------------------------
(
	cd "$WORK" || exit 1
	for f in boot.bin recovery.bin config.tar.gz; do
		[ -f "$f" ] || continue
		sha256sum "$f"
	done > SHA256SUMS
)

BOOT_SHA="$(awk '$2 == "boot.bin" { print $1 }' "$WORK/SHA256SUMS")"
REC_SHA="$(awk '$2 == "recovery.bin" { print $1 }' "$WORK/SHA256SUMS")"
CFG_SHA="$(awk '$2 == "config.tar.gz" { print $1 }' "$WORK/SHA256SUMS")"
BOOT_VER_OFF=$(($(sg350h_boot_ver_off)))
BOOT_VER_LEN=$(($(sg350h_boot_ver_len)))
BOOT_VER="$(dd if="$WORK/boot.bin" bs=1 skip="$BOOT_VER_OFF" count="$BOOT_VER_LEN" 2>/dev/null)"

cat > "$WORK/manifest.json" <<EOF
{
  "format": "sg350h-recovery-backup/1",
  "board": "$BOARD",
  "board_label": "$BOARD_LABEL",
  "board_name": "$BOARD_NAME",
  "created_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "kernel": "$(uname -r)",
  "mode": "$(sg350h_is_initramfs && echo recovery || echo normal)",
  "boot": { "file": "boot.bin", "size": 2097152, "zxboot_version": "$BOOT_VER", "sha256": "$BOOT_SHA" },
  "recovery": { "file": "recovery.bin", "size": $USED, "sha256": "$REC_SHA" }$( [ -n "$CFG_SHA" ] && printf ',\n  "config": { "file": "config.tar.gz", "sha256": "%s" }' "$CFG_SHA" )
}
EOF

say "packing $PKG ..."
tar -czf "$PKG" -C "$OUT_DIR" "$NAME" || {
	echo "backup.sh: tar failed" >&2
	exit 1
}
rm -rf "$WORK"

echo "$PKG"
