#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Install the SG350H stage-2 recovery slot / patched zxboot from an initramfs.
#
# Initial migration to the 179 MiB UBI layout MUST be performed from a RAM
# initramfs (e.g. TFTP-booted ZWRT initramfs.itb) so the old 211 MiB UBI and
# kernel0 can be replaced safely. After flashing recovery + boot here, run
# `sysupgrade -n <new-sysupgrade.bin>` to write kernel1 and rebuild the 179 MiB
# UBI, then reboot.
#
# Writing the boot partition rewrites the only copy of zxboot; a power loss
# during those block writes needs serial/BTL recovery. Do not interrupt it.

PATH="/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

. /usr/share/sg350h-recovery/common.sh
. /lib/functions.sh
. /lib/upgrade/common.sh
. /lib/upgrade/platform.sh

BOOT_IMG_SIZE=2097152
BOOT_IMG_MAGIC="0001ZXIC"
BOOT_IMG_VERSION="SGUV2.0.0B08"
# Stage-2 markers: first instruction of the injected cave blob (`sub sp, sp, #0x900`)
# and the two hook branch words at 0x620dc / 0x624b4 (keep in sync with zxboot_stage2.S).
BOOT_IMG_CAVE_HEX="ff0324d1"
BOOT_IMG_HOOK1_HEX="49f8fe97"
BOOT_IMG_HOOK2_HEX="f6f7fe97"

usage() {
	cat <<-'USAGE'
	Usage: install.sh --recovery <recovery-kernel0.bin> [--boot <boot-patched-2m.bin>]

	  --recovery FILE  Pure-FIT 32 MiB recovery slot image for the "recovery"
	                   MTD partition (kernel0).
	  --boot FILE      Stage-2 patched 2 MiB boot image (SGUV2.0.0B08).
	                   Only accepted while running from an initramfs; rewrites
	                   boot erase blocks 1, 3 and 6 and clears bootmeta.

	Run from a TFTP-booted initramfs for the first migration, then run:
	  sysupgrade -n <sysupgrade.bin>
	to create the 179 MiB UBI and reboot.
	USAGE
}

die() {
	echo "error: $*" >&2
	exit 1
}

validate_recovery_img() {
	local img="$1" size idx cap

	[ -f "$img" ] || die "recovery image not found: $img"
	size="$(wc -c < "$img" 2>/dev/null | tr -d ' ')"
	[ -n "$size" ] && [ "$size" -ge 512 ] || die "recovery image too small"
	idx="$(sg350h_mtd_index recovery)" || die "recovery MTD partition missing (old DTS? boot new initramfs first)"
	cap="$(cat "/sys/class/mtd/mtd${idx}/size" 2>/dev/null)"
	[ -n "$cap" ] && [ "$size" -le "$cap" ] || die "recovery image ($size) exceeds partition ($cap)"
	zte_onu_check_kernel_slot "$img" || die "recovery image failed pure-FIT kernel-slot validation"
}

hex4() {
	dd if="$1" bs=1 skip=$(( $2 )) count=4 2>/dev/null | hexdump -v -n 4 -e '1/1 "%02x"'
}

validate_boot_img() {
	local img="$1" size magic ver cave hook1 hook2

	[ -f "$img" ] || die "boot image not found: $img"
	size="$(wc -c < "$img" 2>/dev/null | tr -d ' ')"
	[ "$size" = "$BOOT_IMG_SIZE" ] || die "boot image must be $BOOT_IMG_SIZE bytes, got $size"
	magic="$(dd if="$img" bs=1 skip=128 count=8 2>/dev/null)"
	[ "$magic" = "$BOOT_IMG_MAGIC" ] || die "boot image missing ZXIC BootROM magic"
	ver="$(dd if="$img" bs=1 skip=$((0xd1600)) count=12 2>/dev/null)"
	[ "$ver" = "$BOOT_IMG_VERSION" ] || die "boot image is not stage-2 patched ($BOOT_IMG_VERSION)"
	cave="$(hex4 "$img" 0x20200)"
	[ "$cave" = "$BOOT_IMG_CAVE_HEX" ] || die "boot image cave marker mismatch"
	hook1="$(hex4 "$img" 0x620dc)"
	[ "$hook1" = "$BOOT_IMG_HOOK1_HEX" ] || die "boot image slot hook mismatch"
	hook2="$(hex4 "$img" 0x624b4)"
	[ "$hook2" = "$BOOT_IMG_HOOK2_HEX" ] || die "boot image bootargs hook mismatch"
}

flash_recovery_partition() {
	local img="$1" idx dev

	idx="$(sg350h_mtd_index recovery)" || { echo "error: recovery MTD partition missing" >&2; return 1; }
	dev="/dev/mtd${idx}"
	[ -c "$dev" ] || { echo "error: $dev missing" >&2; return 1; }

	echo "erasing recovery partition ($dev) ..."
	flash_erase "$dev" 0 0 || return 1
	echo "writing recovery slot image ($(wc -c < "$img" | tr -d ' ') bytes) ..."
	nandwrite -p "$dev" "$img" || return 1
	sync
}

# The stage-2 patch only changes erase blocks 1 (cave), 3 (hooks) and 6
# (version marker). Keep block 0 (BootROM header + BTL) and all other blocks
# untouched to reduce risk and write time.
flash_boot_changed_blocks() {
	local img="$1" idx dev blk tmp

	idx="$(sg350h_mtd_index boot)" || { echo "error: boot MTD partition missing" >&2; return 1; }
	dev="/dev/mtd${idx}"
	[ -c "$dev" ] || { echo "error: $dev missing" >&2; return 1; }
	[ "$(cat "/sys/class/mtd/mtd${idx}/erasesize" 2>/dev/null)" = "131072" ] || {
		echo "error: unexpected boot erasesize" >&2
		return 1
	}
	[ "$(cat "/sys/class/mtd/mtd${idx}/size" 2>/dev/null)" -ge $((0xe0000)) ] || {
		echo "error: boot partition smaller than 7 erase blocks" >&2
		return 1
	}

	for blk in 1 3 6; do
		tmp="/tmp/sg350h-boot-block${blk}.bin"
		dd if="$img" of="$tmp" bs=131072 skip="$blk" count=1 2>/dev/null || return 1
		[ "$(wc -c < "$tmp" | tr -d ' ')" = "131072" ] || return 1
		echo "erasing boot erase block $blk @ $(printf '0x%x' $((blk * 0x20000))) ..."
		flash_erase "$dev" $((blk * 0x20000)) 1 || return 1
		echo "writing boot erase block $blk ..."
		nandwrite -p -s $((blk * 0x20000)) "$dev" "$tmp" || return 1
		rm -f "$tmp"
	done
	sync
}

RECOVERY_IMG=""
BOOT_IMG=""

while [ "$#" -gt 0 ]; do
	case "$1" in
		--recovery)
			[ "$#" -ge 2 ] || die "--recovery needs a file"
			RECOVERY_IMG="$2"; shift 2 ;;
		--boot)
			[ "$#" -ge 2 ] || die "--boot needs a file"
			BOOT_IMG="$2"; shift 2 ;;
		-h|--help)
			usage; exit 0 ;;
		*)
			usage >&2; die "unknown argument: $1" ;;
	esac
done

sg350h_board_match || die "this installer only supports SG350H (star,sg350h)"

if [ -n "$BOOT_IMG" ]; then
	sg350h_is_initramfs || die "refusing to rewrite zxboot from a normal boot; TFTP-boot the new initramfs first"
else
	[ -n "$RECOVERY_IMG" ] || { usage >&2; exit 1; }
fi
[ -n "$RECOVERY_IMG" ] || die "--recovery <file> is required"

command -v flash_erase >/dev/null 2>&1 || [ -x /usr/sbin/flash_erase ] || die "flash_erase missing"
command -v nandwrite >/dev/null 2>&1 || [ -x /usr/sbin/nandwrite ] || die "nandwrite missing"

# Validate everything before touching NAND.
validate_recovery_img "$RECOVERY_IMG"
if [ -n "$BOOT_IMG" ]; then
	validate_boot_img "$BOOT_IMG"
fi

echo "=== SG350H stage-2 recovery installer ==="
echo "mode: $(sg350h_is_initramfs && echo initramfs || echo normal-boot)"
echo "recovery image: $RECOVERY_IMG"
[ -n "$BOOT_IMG" ] && echo "boot image: $BOOT_IMG"

flash_recovery_partition "$RECOVERY_IMG" || die "failed to flash recovery partition"

if [ -n "$BOOT_IMG" ]; then
	echo "WARNING: rewriting zxboot blocks 1/3/6; DO NOT cut power or reboot!"
	flash_boot_changed_blocks "$BOOT_IMG" || die "failed to flash patched boot image (do not reboot; re-run installer)"
	if sg350h_bootmeta_clear; then
		echo "bootmeta cleared (tries=0)"
	else
		echo "WARNING: failed to clear bootmeta (patched zxboot will initialize it)" >&2
	fi
fi

sync
echo "=== installation complete ==="
if [ -n "$BOOT_IMG" ]; then
	echo "Next: from this initramfs run:  sysupgrade -n <sysupgrade.bin>"
	echo "That formats the 179 MiB UBI, writes kernel1 and reboots."
fi
