#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Install the stage-2 recovery slot / patched zxboot from an initramfs on
# supported ZX279133 boards (STAR SG350H, Skyworth SK-D840N).
#
# Initial migration to the reduced-UBI layout (SG350H: 179 MiB, SK-D840N:
# 164 MiB) MUST be performed from a RAM initramfs (e.g. TFTP-booted ZWRT
# initramfs.itb) so the old UBI and OEM kernel0/ubiconcat0 can be replaced
# safely. After flashing recovery + boot here, run
# `sysupgrade -n <new-sysupgrade.bin>` to write kernel1 and rebuild the UBI,
# then reboot.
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

BOARD=""
BOARD_LABEL=""
BOOT_VERSION=""
BOOT_VER_OFF=""
BOOT_VER_LEN=""
BOOT_CAVE_HEX=""
BOOT_HOOKS=""
BOOT_BLOCKS=""
BOOT_MIN_SIZE=""
UBI_TARGET=""

usage() {
	cat <<-'USAGE'
	Usage: install.sh --recovery <recovery-slot.bin> [--boot <boot-patched-2m.bin>]
	       install.sh --check          Read-only health report (no writes)

	  --recovery FILE  Pure-FIT 32 MiB recovery slot image for the "recovery"
	                   MTD partition.
	  --boot FILE      Stage-2 patched 2 MiB boot image for the detected board
	                   (SG350H: SGUV2.0.0B08, blocks 1/3/6; SK-D840N: rec308776,
	                   blocks 1/3/4). Only accepted from an initramfs.

	Run from a TFTP-booted initramfs for the first migration, then run:
	  sysupgrade -n <sysupgrade.bin>
	to create the reduced UBI (SG350H 179 MiB / SK-D840N 164 MiB) and reboot.

	Before --boot, create a backup with sg350h-backup so the original boot
	partition and recovery slot can be put back without a serial cable.
	USAGE
}

die() {
	echo "error: $*" >&2
	exit 1
}

setup_board() {
	case "$1" in
	sg350h)
		BOARD_LABEL="star,sg350h (STAR SG350H)"
		BOOT_VERSION="SGUV2.0.0B08"
		BOOT_VER_OFF=0xd1600
		BOOT_VER_LEN=12
		# First instruction of the injected cave blob (sub sp, sp, #0x900)
		# and hook BL words at 0x620dc / 0x624b4.
		BOOT_CAVE_HEX="ff0324d1"
		BOOT_HOOKS="slot_select:0x620dc:49f8fe97 bootargs:0x624b4:f6f7fe97"
		BOOT_BLOCKS="1 3 6"
		BOOT_MIN_SIZE=$((0xe0000))
		UBI_TARGET="179 MiB"
		;;
	sk-d840n)
		BOARD_LABEL="skyworth,sk-d840n (Skyworth SK-D840N)"
		BOOT_VERSION="rec308776"
		BOOT_VER_OFF=0x92927
		BOOT_VER_LEN=9
		# Cave blob first word and hooks at 0x62d90 / 0x63140 / 0x631d0.
		BOOT_CAVE_HEX="ff0324d1"
		BOOT_HOOKS="slot_select:0x62d90:1cf5fe97 stash_slot:0x63140:d6f4fe97 bootargs:0x631d0:b5f4fe97"
		BOOT_BLOCKS="1 3 4"
		BOOT_MIN_SIZE=$((0xa0000))
		UBI_TARGET="164 MiB"
		;;
	*)
		die "unsupported board (supported: star,sg350h, skyworth,sk-d840n)"
		;;
	esac
}

validate_recovery_img() {
	local img="$1" size idx cap

	[ -f "$img" ] || die "recovery image not found: $img"
	size="$(wc -c < "$img" 2>/dev/null | tr -d ' ')"
	[ -n "$size" ] && [ "$size" -ge 512 ] || die "recovery image too small"
	idx="$(sg350h_mtd_index recovery)" || die "recovery MTD partition missing (boot the new DTS/initramfs first)"
	cap="$(cat "/sys/class/mtd/mtd${idx}/size" 2>/dev/null)"
	[ -n "$cap" ] && [ "$size" -le "$cap" ] || die "recovery image ($size) exceeds partition ($cap)"
	zte_onu_check_kernel_slot "$img" || die "recovery image failed pure-FIT kernel-slot validation"
}

hex4() {
	dd if="$1" bs=1 skip=$(( $2 )) count=4 2>/dev/null | hexdump -v -n 4 -e '1/1 "%02x"'
}

validate_boot_img() {
	local img="$1" size magic ver cave spec name rest off want got

	[ -f "$img" ] || die "boot image not found: $img"
	size="$(wc -c < "$img" 2>/dev/null | tr -d ' ')"
	[ "$size" = "$BOOT_IMG_SIZE" ] || die "boot image must be $BOOT_IMG_SIZE bytes, got $size"
	magic="$(dd if="$img" bs=1 skip=128 count=8 2>/dev/null)"
	[ "$magic" = "$BOOT_IMG_MAGIC" ] || die "boot image missing ZXIC BootROM magic"
	ver="$(dd if="$img" bs=1 skip=$((BOOT_VER_OFF)) count="$BOOT_VER_LEN" 2>/dev/null)"
	[ "$ver" = "$BOOT_VERSION" ] || die "boot image is not stage-2 patched for $BOARD ($BOOT_VERSION)"
	cave="$(hex4 "$img" 0x20200)"
	[ "$cave" = "$BOOT_CAVE_HEX" ] || die "boot image cave marker mismatch"
	for spec in $BOOT_HOOKS; do
		name="${spec%%:*}"
		rest="${spec#*:}"
		off="${rest%%:*}"
		want="${rest#*:}"
		got="$(hex4 "$img" "$off")"
		[ "$got" = "$want" ] || die "boot image $name hook mismatch (got $got, want $want)"
	done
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

# The stage-2 patch only changes the erase blocks holding the cave, hooks and
# version marker (SG350H: 1/3/6, SK-D840N: 1/3/4). Keep block 0 (BootROM
# header + BTL), the env block and all other blocks untouched.
flash_boot_changed_blocks() {
	local img="$1" idx dev blk tmp

	idx="$(sg350h_mtd_index boot)" || { echo "error: boot MTD partition missing" >&2; return 1; }
	dev="/dev/mtd${idx}"
	[ -c "$dev" ] || { echo "error: $dev missing" >&2; return 1; }
	[ "$(cat "/sys/class/mtd/mtd${idx}/erasesize" 2>/dev/null)" = "131072" ] || {
		echo "error: unexpected boot erasesize" >&2
		return 1
	}
	[ "$(cat "/sys/class/mtd/mtd${idx}/size" 2>/dev/null)" -ge "$BOOT_MIN_SIZE" ] || {
		echo "error: boot partition smaller than required by $BOARD" >&2
		return 1
	}

	for blk in $BOOT_BLOCKS; do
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

# --check is read-only and must work even when the installer's own board
# detection would refuse (e.g. an unexpected DT compatible), so hand it off
# before any write-capable setup runs.
if [ "${1:-}" = "--check" ]; then
	shift
	exec "$SG350H_RECOVERY_DIR/check.sh" "$@"
fi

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

BOARD="$(sg350h_board_id)" || die "supported boards: star,sg350h, skyworth,sk-d840n"
setup_board "$BOARD"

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

BLOCKS_DISP="$(echo "$BOOT_BLOCKS" | tr ' ' '/')"
if [ -n "$BOOT_IMG" ]; then
	echo "hint: run 'sg350h-backup' first to save the current boot partition" >&2
fi

echo "=== $BOARD_LABEL stage-2 recovery installer ==="
echo "mode: $(sg350h_is_initramfs && echo initramfs || echo normal-boot)"
echo "recovery image: $RECOVERY_IMG"
[ -n "$BOOT_IMG" ] && echo "boot image: $BOOT_IMG"

flash_recovery_partition "$RECOVERY_IMG" || die "failed to flash recovery partition"

if [ -n "$BOOT_IMG" ]; then
	echo "WARNING: rewriting zxboot blocks $BLOCKS_DISP; DO NOT cut power or reboot!"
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
	echo "That formats the $UBI_TARGET UBI, writes kernel1 and reboots."
fi
