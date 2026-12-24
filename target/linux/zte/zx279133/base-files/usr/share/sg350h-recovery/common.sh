#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# ZX279133 recovery runtime: shared helpers (SG350H / SK-D840N).
# Sourced by the init script, CGI, flash/backup/restore/check helpers and the
# normal-system tools.

# Legacy directory/prefix names are kept for compatibility with existing
# commands, files and cmdline marker.
SG350H_RECOVERY_DIR=/usr/share/sg350h-recovery
SG350H_RECOVERY_WWW=/www/recovery
SG350H_RECOVERY_TMP=/tmp/sg350h-recovery
SG350H_RECOVERY_UPLOAD="$SG350H_RECOVERY_TMP/upload.bin"
SG350H_RECOVERY_LOG="$SG350H_RECOVERY_TMP/flash.log"
SG350H_RECOVERY_ACTIVE="$SG350H_RECOVERY_TMP/active"

SG350H_CRC_AWK="$SG350H_RECOVERY_DIR/crc32.awk"
SG350H_BOOTMETA_AWK="$SG350H_RECOVERY_DIR/bootmeta.awk"
SG350H_BOOTMETA_CLEAR_IMG="$SG350H_RECOVERY_DIR/bootmeta-clear.bin"
SG350H_BOOTMETA_REQUEST_IMG="$SG350H_RECOVERY_DIR/bootmeta-request.bin"

# Return the board id (sg350h or sk-d840n) from the DT compatible string.
sg350h_board_id() {
	local compat

	[ -r /proc/device-tree/compatible ] || return 1
	compat="$(tr '\0' '\n' < /proc/device-tree/compatible 2>/dev/null)"
	case "$compat" in
	*'star,sg350h'*) echo sg350h; return 0 ;;
	*'skyworth,sk-d840n'*) echo sk-d840n; return 0 ;;
	esac
	return 1
}

# Board gate: STAR SG350H (star,sg350h) or Skyworth SK-D840N (skyworth,sk-d840n).
sg350h_board_match() {
	sg350h_board_id >/dev/null
}

# Human-readable DT compatible for logs / UI.
sg350h_board_label() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo 'star,sg350h' ;;
	sk-d840n) echo 'skyworth,sk-d840n' ;;
	*) echo unknown ;;
	esac
}

# Marketing name for the web UI.
sg350h_board_name() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo 'STAR SG350H' ;;
	sk-d840n) echo 'Skyworth SK-D840N' ;;
	*) echo 'ZX279133' ;;
	esac
}

# --- per-board stage-2 zxboot profile ------------------------------------
# Every value below describes the patched boot image that install.sh accepts
# and check.sh audits. Keep in sync with zxboot_patch.py and the docs.
sg350h_boot_version() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo SGUV2.0.0B08 ;;
	sk-d840n) echo rec308776 ;;
	*) return 1 ;;
	esac
}

sg350h_boot_ver_off() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo 0xd1600 ;;
	sk-d840n) echo 0x92927 ;;
	*) return 1 ;;
	esac
}

sg350h_boot_ver_len() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo 12 ;;
	sk-d840n) echo 9 ;;
	*) return 1 ;;
	esac
}

# Erase blocks of the boot partition that the stage-2 patch actually changes.
sg350h_boot_blocks() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo '1 3 6' ;;
	sk-d840n) echo '1 3 4' ;;
	*) return 1 ;;
	esac
}

# name:offset:expected-first-word of every patched hook instruction.
sg350h_boot_hooks() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo 'slot_select:0x620dc:49f8fe97 bootargs:0x624b4:f6f7fe97' ;;
	sk-d840n) echo 'slot_select:0x62d90:1cf5fe97 stash_slot:0x63140:d6f4fe97 bootargs:0x631d0:b5f4fe97' ;;
	*) return 1 ;;
	esac
}

# First instruction of the injected cave blob (sub sp, sp, #0x900).
sg350h_boot_cave_hex() {
	echo ff0324d1
}

# Initramfs / recovery kernel detection.
# Normal boot: / is overlay (or squashfs/ubifs via initramfs switch_root).
# Recovery boot: / is rootfs/ramfs/tmpfs, or explicit cmdline override.
sg350h_is_initramfs() {
	case " $(cat /proc/cmdline 2>/dev/null) " in
	*' sg350h.recovery=1 '*) return 0 ;;
	esac

	local fstype
	fstype="$(awk '$2 == "/" { print $3; exit }' /proc/mounts 2>/dev/null)"
	case "$fstype" in
	rootfs|ramfs|tmpfs) return 0 ;;
	esac
	return 1
}

# True only when running on a supported board from an initramfs (i.e. the
# recovery slot or a manually TFTP-booted initramfs image).
sg350h_is_recovery() {
	sg350h_board_match && sg350h_is_initramfs
}

sg350h_kv() {
	local key="$1" file="$2"
	awk -v k="$key" 'index($0, k "=") == 1 { sub("^[^=]*=", ""); print; exit }' "$file" 2>/dev/null
}

# --- MTD helpers ---------------------------------------------------------

# Find MTD partition index by kernel label, e.g. sg350h_mtd_index recovery.
sg350h_mtd_index() {
	local want="$1" d
	for d in /sys/class/mtd/mtd[0-9]*; do
		[ -r "$d/name" ] || continue
		if [ "$(cat "$d/name" 2>/dev/null)" = "$want" ]; then
			echo "${d##*/mtd}"
			return 0
		fi
	done
	return 1
}

sg350h_mtd_dev() {
	local idx
	idx="$(sg350h_mtd_index "$1")" || return 1
	echo "/dev/mtd${idx}"
}

sg350h_mtd_attr() {
	local idx
	idx="$(sg350h_mtd_index "$1")" || return 1
	cat "/sys/class/mtd/mtd${idx}/$2" 2>/dev/null
}

# --- CRC32 (no crc32 applet in the initramfs) ----------------------------

# sg350h_crc32 <file> [offset] [length] -> 8 lowercase hex digits
sg350h_crc32() {
	local file="$1" off="${2:-0}" len="${3:-}"

	[ -r "$file" ] || return 1
	if [ -n "$len" ]; then
		od -An -v -tu1 -j "$off" -N "$len" "$file" 2>/dev/null
	else
		od -An -v -tu1 "$file" 2>/dev/null
	fi | awk -f "$SG350H_CRC_AWK"
}

# sg350h_u32le_hex <file> <offset> -> 8 lowercase hex digits
# Reads a little-endian u32 and prints it big-endian (crc32 style).  Byte order
# is reversed as text on purpose: 32-bit values above 2^31 are not portable
# through the numeric %08x of busybox/BSD awk or the shell printf builtin.
sg350h_u32le_hex() {
	local file="$1" off="$2"

	[ -r "$file" ] || return 1
	od -An -v -tx1 -j "$off" -N 4 "$file" 2>/dev/null | tr -d ' \n' |
		awk '{ printf "%s%s%s%s\n", substr($0, 7, 2), substr($0, 5, 2), substr($0, 3, 2), substr($0, 1, 2) }'
}

# --- bootmeta ------------------------------------------------------------
# Bootmeta lives in different boot-partition erase blocks per board:
#   SG350H   block 11 @ 0x160000 (U-Boot ends 0x0d1630, env block 12)
#   SK-D840N block 13 @ 0x1a0000 (U-Boot ends 0x0c8000, env block 12, blocks
#            14-15 remain FF reserve)
sg350h_bootmeta_off() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo 0x160000 ;;
	sk-d840n) echo 0x1a0000 ;;
	*) return 1 ;;
	esac
}

sg350h_bootmeta_block() {
	case "$(sg350h_board_id 2>/dev/null)" in
	sg350h) echo 11 ;;
	sk-d840n) echo 13 ;;
	*) return 1 ;;
	esac
}

# Dump the erase block holding bootmeta into a file (131072 bytes).
sg350h_bootmeta_read() {
	local out="$1" dev off

	dev="$(sg350h_mtd_dev boot)" || return 1
	off="$(sg350h_bootmeta_off)" || return 1
	dd if="$dev" of="$out" bs=131072 skip=$((off / 131072)) count=1 \
		2>/dev/null || return 1
	[ "$(wc -c < "$out" | tr -d ' ')" = "131072" ] || return 1
	return 0
}

# Parse a bootmeta page into BM_* shell variables (see bootmeta.awk).
# Sets: BM_PRESENT BM_MAGIC BM_VERSION BM_MAX BM_TRIES BM_FLAGS BM_SEQ
#       BM_CRC BM_CRC_STORED BM_CRC_OK BM_VALID BM_FORCE BM_REQUEST
sg350h_bootmeta_parse() {
	local file="$1" line

	BM_PRESENT=0; BM_MAGIC=bad; BM_VERSION=0; BM_MAX=0; BM_TRIES=0
	BM_FLAGS=0; BM_SEQ=0; BM_CRC=00000000; BM_CRC_STORED=00000000
	BM_CRC_OK=0; BM_VALID=0; BM_FORCE=0; BM_REQUEST=0

	line="$(od -An -v -tu1 -N 32 "$file" 2>/dev/null | awk -f "$SG350H_BOOTMETA_AWK")"
	[ -n "$line" ] || return 1
	eval "$line"
	return 0
}

# Read + parse in one call; leaves BM_* in the caller's scope.
sg350h_bootmeta_refresh() {
	local tmp="$SG350H_RECOVERY_TMP/bootmeta.read"

	mkdir -p "$SG350H_RECOVERY_TMP"
	rm -f "$tmp"
	sg350h_bootmeta_read "$tmp" || return 1
	sg350h_bootmeta_parse "$tmp" || return 1
	rm -f "$tmp"
	return 0
}

# Write a 2048-byte bootmeta page image into the board's bootmeta block.
# Only that erase block is erased; the U-Boot env block 12 is never touched.
# Returns non-zero on any tool/erase/write/verify failure.
sg350h_bootmeta_write() {
	local img="$1" idx dev off blk flash_erase_cmd nandwrite_cmd
	local tmp="$SG350H_RECOVERY_TMP/bootmeta.verify"

	idx="$(sg350h_mtd_index boot)" || {
		echo "sg350h_bootmeta_write: boot MTD partition not found" >&2
		return 1
	}
	dev="/dev/mtd${idx}"
	off="$(sg350h_bootmeta_off)" || {
		echo "sg350h_bootmeta_write: unsupported board" >&2
		return 1
	}
	blk="$(sg350h_bootmeta_block)" || return 1
	[ -c "$dev" ] || {
		echo "sg350h_bootmeta_write: $dev missing" >&2
		return 1
	}
	[ -s "$img" ] || {
		echo "sg350h_bootmeta_write: $img missing" >&2
		return 1
	}
	flash_erase_cmd="$(command -v flash_erase 2>/dev/null || echo /usr/sbin/flash_erase)"
	nandwrite_cmd="$(command -v nandwrite 2>/dev/null || echo /usr/sbin/nandwrite)"
	[ -x "$flash_erase_cmd" ] || {
		echo "sg350h_bootmeta_write: flash_erase not found" >&2
		return 1
	}
	[ -x "$nandwrite_cmd" ] || {
		echo "sg350h_bootmeta_write: nandwrite not found" >&2
		return 1
	}

	# flash_erase <dev> <start offset> <erase block count>
	if ! "$flash_erase_cmd" "$dev" "$off" 1 >/dev/null 2>&1; then
		echo "sg350h_bootmeta_write: erase block $blk failed on $dev" >&2
		return 1
	fi
	if ! "$nandwrite_cmd" -p -s "$off" "$dev" "$img" >/dev/null 2>&1; then
		echo "sg350h_bootmeta_write: write failed on $dev" >&2
		return 1
	fi
	sync

	# Read back the first 32 bytes and compare with what we wrote.
	mkdir -p "$SG350H_RECOVERY_TMP"
	if sg350h_bootmeta_read "$tmp"; then
		if [ "$(od -An -v -tu1 -N 32 "$tmp" 2>/dev/null)" != \
		     "$(od -An -v -tu1 -N 32 "$img" 2>/dev/null)" ]; then
			echo "sg350h_bootmeta_write: read-back mismatch on $dev" >&2
			rm -f "$tmp"
			return 1
		fi
	fi
	rm -f "$tmp"
	return 0
}

# Write a zeroed bootmeta page (tries=0, flags=0, max_tries=3, valid CRC).
sg350h_bootmeta_clear() {
	sg350h_bootmeta_write "$SG350H_BOOTMETA_CLEAR_IMG"
}

# Request one recovery boot (flags |= RECOVERY_REQUEST) and reboot later.
sg350h_bootmeta_request() {
	sg350h_bootmeta_write "$SG350H_BOOTMETA_REQUEST_IMG"
}

# --- recovery slot -------------------------------------------------------
# The slot starts with the 0x1e0-byte ZTE vendor header:
#   0x054 header+FIT padding size   0x058 FIT size   0x05c FIT offset (0x1e0)
#   0x060 FIT CRC32                  0x068 image total size   0x110 header CRC32
# sg350h_slot_info fills SLOT_* variables for the recovery partition.
sg350h_slot_info() {
	local dev="$1" tmp="$SG350H_RECOVERY_TMP/slot.head"

	mkdir -p "$SG350H_RECOVERY_TMP"
	SLOT_PRESENT=0; SLOT_FIT=0; SLOT_USED=0; SLOT_CAP=0
	SLOT_HDR_CRC_OK=0; SLOT_HEADER=0

	[ -n "$dev" ] && [ -c "$dev" ] || return 1
	# Offset 0x160000-style block reads work, but page 0 is enough here.
	dd if="$dev" of="$tmp" bs=2048 count=1 2>/dev/null || return 1
	SLOT_PRESENT=1
	SLOT_HEADER="$(od -An -v -tu1 -j $((0x1e0)) -N 4 "$tmp" 2>/dev/null | tr -s ' ' ' ' | sed 's/^ //')"
	case "$SLOT_HEADER" in
	"208 13 254 237") SLOT_FIT=1 ;;
	esac
	SLOT_USED="$(od -An -v -tu1 -j $((0x68)) -N 4 "$tmp" 2>/dev/null | awk '{ printf "%d", $1 + $2*256 + $3*65536 + $4*16777216 }')"
	SLOT_FIT_CRC="$(od -An -v -tx1 -j $((0x60)) -N 4 "$tmp" 2>/dev/null | tr -d ' \n')"
	rm -f "$tmp"

	SLOT_CAP="$(sg350h_mtd_attr recovery size 2>/dev/null)"
	case "$SLOT_USED" in
	''|*[!0-9]*) SLOT_USED=0 ;;
	esac
	if [ "${SLOT_USED:-0}" -gt 4096 ] && [ "${SLOT_USED:-0}" -le "${SLOT_CAP:-0}" ]; then
		SLOT_USED=$(( (SLOT_USED + 2047) / 2048 * 2048 ))
	else
		SLOT_USED=0
	fi
	return 0
}

# --- misc ---------------------------------------------------------------
sg350h_json_escape() {
	printf '%s' "$1" | tr '\r\n\t' '   ' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

sg350h_human_size() {
	awk -v b="${1:-0}" 'BEGIN {
		if (b >= 1048576) printf "%.2f MiB", b / 1048576;
		else if (b >= 1024) printf "%.1f KiB", b / 1024;
		else printf "%d B", b;
	}'
}
