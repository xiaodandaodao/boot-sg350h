#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# ZX279133 recovery runtime: shared helpers (SG350H / SK-D840N).
# Sourced by the init script, CGI and flash helper.

# Legacy directory/prefix names are kept for compatibility with existing
# commands, files and cmdline marker.
SG350H_RECOVERY_DIR=/usr/share/sg350h-recovery
SG350H_RECOVERY_WWW=/www/recovery
SG350H_RECOVERY_TMP=/tmp/sg350h-recovery
SG350H_RECOVERY_UPLOAD="$SG350H_RECOVERY_TMP/upload.bin"
SG350H_RECOVERY_LOG="$SG350H_RECOVERY_TMP/flash.log"
SG350H_RECOVERY_ACTIVE="$SG350H_RECOVERY_TMP/active"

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

# Bootmeta lives in different boot-partition erase blocks per board:
#   SG350H   block 11 @ 0x160000 (U-Boot ends 0x0d1630, env block 12)
#   SK-D840N block 13 @ 0x1a0000 (U-Boot ends 0x0c8000, env block 12, blocks
#            14-15 remain FF reserve)
SG350H_BOOTMETA_IMG="$SG350H_RECOVERY_DIR/bootmeta-clear.bin"

sg350h_bootmeta_off() {
	case "$(sg350h_board_id)" in
	sg350h) echo 0x160000 ;;
	sk-d840n) echo 0x1a0000 ;;
	*) return 1 ;;
	esac
}

sg350h_bootmeta_block() {
	case "$(sg350h_board_id)" in
	sg350h) echo 11 ;;
	sk-d840n) echo 13 ;;
	*) return 1 ;;
	esac
}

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

# Write a zeroed bootmeta page (tries=0, flags=0, max_tries=3, valid CRC) to
# the board's bootmeta block. Only that erase block is erased; U-Boot env
# block 12 is never touched. Returns non-zero on any tool/erase/write failure.
sg350h_bootmeta_clear() {
	local idx dev img flash_erase_cmd nandwrite_cmd off blk

	idx="$(sg350h_mtd_index boot)" || {
		echo "sg350h_bootmeta_clear: boot MTD partition not found" >&2
		return 1
	}
	dev="/dev/mtd${idx}"
	img="$SG350H_BOOTMETA_IMG"
	off="$(sg350h_bootmeta_off)" || {
		echo "sg350h_bootmeta_clear: unsupported board" >&2
		return 1
	}
	blk="$(sg350h_bootmeta_block)" || return 1
	[ -c "$dev" ] || {
		echo "sg350h_bootmeta_clear: $dev missing" >&2
		return 1
	}
	[ -s "$img" ] || {
		echo "sg350h_bootmeta_clear: $img missing" >&2
		return 1
	}
	flash_erase_cmd="$(command -v flash_erase 2>/dev/null || echo /usr/sbin/flash_erase)"
	nandwrite_cmd="$(command -v nandwrite 2>/dev/null || echo /usr/sbin/nandwrite)"
	[ -x "$flash_erase_cmd" ] || {
		echo "sg350h_bootmeta_clear: flash_erase not found" >&2
		return 1
	}
	[ -x "$nandwrite_cmd" ] || {
		echo "sg350h_bootmeta_clear: nandwrite not found" >&2
		return 1
	}

	# flash_erase <dev> <start offset> <erase block count>
	if ! "$flash_erase_cmd" "$dev" "$off" 1 >/dev/null 2>&1; then
		echo "sg350h_bootmeta_clear: erase block $blk failed on $dev" >&2
		return 1
	fi
	if ! "$nandwrite_cmd" -p -s "$off" "$dev" "$img" >/dev/null 2>&1; then
		echo "sg350h_bootmeta_clear: write clear bootmeta failed on $dev" >&2
		return 1
	fi
	sync
	return 0
}