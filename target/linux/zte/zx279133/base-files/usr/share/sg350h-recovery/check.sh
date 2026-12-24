#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Read-only health audit for the ZX279133 recovery setup (SG350H / SK-D840N).
# Never writes flash. Used by:
#   * the recovery web UI  (GET /cgi-bin/recovery?action=check)
#   * install.sh --check   (human readable)
#
# Usage: check.sh [--json]

. /usr/share/sg350h-recovery/common.sh

JSON=0
[ "${1:-}" = "--json" ] && JSON=1

TMPD="$SG350H_RECOVERY_TMP/check"
rm -rf "$TMPD"
mkdir -p "$TMPD" || exit 1

BOARD="$(sg350h_board_id 2>/dev/null)"
BOARD_LABEL="$(sg350h_board_label)"
BOARD_NAME="$(sg350h_board_name)"

overall_ok=1
CHECK_JSON=""

add_check() { # name ok detail
	[ "$2" = 1 ] || overall_ok=0
	CHECK_JSON="$CHECK_JSON${CHECK_JSON:+,}{\"name\":\"$(sg350h_json_escape "$1")\",\"ok\":$([ "$2" = 1 ] && echo true || echo false),\"detail\":\"$(sg350h_json_escape "$3")\"}"
}

# Read one 2048-byte page from an MTD char device (reads must be page aligned).
read_page() { # dev page out
	dd if="$1" of="$3" bs=2048 skip="$2" count=1 2>/dev/null || return 1
	[ "$(wc -c < "$3" 2>/dev/null | tr -d ' ')" = "2048" ] || return 1
	return 0
}

# Bytes at an offset of a file -> lowercase hex without separators.
hex_bytes() { # file offset count
	od -An -v -tx1 -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n'
}

le32() { # file offset -> decimal
	od -An -v -tu1 -j "$2" -N 4 "$1" 2>/dev/null |
		awk '{ printf "%d", $1 + $2 * 256 + $3 * 65536 + $4 * 16777216 }'
}

# --- boot partition ------------------------------------------------------
BOOT_DEV="$(sg350h_mtd_dev boot 2>/dev/null)"
BOOT_SIZE="$(sg350h_mtd_attr boot size 2>/dev/null)"
BOOT_ERASE="$(sg350h_mtd_attr boot erasesize 2>/dev/null)"
BOOT_MAGIC_OK=0
BOOT_VERSION=""
BOOT_VERSION_OK=0
BOOT_CAVE_OK=0
HOOK_JSON=""
HOOK_FAIL=""

if [ -n "$BOOT_DEV" ] && [ -c "$BOOT_DEV" ]; then
	add_check "boot-partition" 1 "$BOOT_DEV，$(( ${BOOT_SIZE:-0} / 1024 )) KiB，擦除块 ${BOOT_ERASE:-?} B"
else
	add_check "boot-partition" 0 "未找到 boot 分区"
	BOOT_DEV=""
fi

# BootROM vendor magic "0001ZXIC" sits at offset 128 of the boot partition.
if [ -c "$BOOT_DEV" ] && read_page "$BOOT_DEV" 0 "$TMPD/p0"; then
	[ "$(hex_bytes "$TMPD/p0" 128 8)" = "303030315a584943" ] && BOOT_MAGIC_OK=1
	add_check "boot-magic" "$BOOT_MAGIC_OK" \
		"$([ "$BOOT_MAGIC_OK" = 1 ] && echo '0001ZXIC 存在' || echo '缺少 ZXIC BootROM 标识')"
fi

# Version string of the patched zxboot (block 6 on SG350H, block 4 on SK-D840N).
VER_OFF="$(sg350h_boot_ver_off 2>/dev/null)"
VER_LEN="$(sg350h_boot_ver_len 2>/dev/null)"
WANT_VER="$(sg350h_boot_version 2>/dev/null)"
if [ -c "$BOOT_DEV" ] && [ -n "$VER_OFF" ]; then
	VER_PAGE=$((VER_OFF / 2048))
	VER_IN=$((VER_OFF % 2048))
	if read_page "$BOOT_DEV" "$VER_PAGE" "$TMPD/ver"; then
		BOOT_VERSION="$(dd if="$TMPD/ver" bs=1 skip="$VER_IN" count="$VER_LEN" 2>/dev/null)"
		[ "$BOOT_VERSION" = "$WANT_VER" ] && BOOT_VERSION_OK=1
	fi
	add_check "boot-version" "$BOOT_VERSION_OK" \
		"$([ "$BOOT_VERSION_OK" = 1 ] && echo "阶段二标记 $WANT_VER" || echo "期望 $WANT_VER，实际 '${BOOT_VERSION:-空}'")"
fi

# Injected cave blob first instruction.
CAVE_OFF=$((0x20200))
if [ -c "$BOOT_DEV" ] && read_page "$BOOT_DEV" $((CAVE_OFF / 2048)) "$TMPD/cave"; then
	[ "$(hex_bytes "$TMPD/cave" $((CAVE_OFF % 2048)) 4)" = "$(sg350h_boot_cave_hex)" ] && BOOT_CAVE_OK=1
	add_check "boot-cave" "$BOOT_CAVE_OK" \
		"$([ "$BOOT_CAVE_OK" = 1 ] && echo '注入代码存在' || echo '注入区首指令不匹配')"
fi

# Hook instructions.
for spec in $(sg350h_boot_hooks 2>/dev/null); do
	hook_name="${spec%%:*}"
	rest="${spec#*:}"
	hook_off="${rest%%:*}"
	want="${rest#*:}"
	got=""
	if [ -c "$BOOT_DEV" ] && read_page "$BOOT_DEV" $((hook_off / 2048)) "$TMPD/h"; then
		got="$(hex_bytes "$TMPD/h" $((hook_off % 2048)) 4)"
	fi
	if [ "$got" = "$want" ]; then
		state=1
	else
		state=0
		HOOK_FAIL="${HOOK_FAIL}${HOOK_FAIL:+, }$hook_name"
	fi
	HOOK_JSON="$HOOK_JSON${HOOK_JSON:+,}{\"name\":\"$hook_name\",\"ok\":$state,\"got\":\"${got:-}\",\"want\":\"$want\"}"
	rm -f "$TMPD/h"
done
if [ -n "$(sg350h_boot_hooks 2>/dev/null)" ]; then
	add_check "boot-hooks" "$([ -z "$HOOK_FAIL" ] && echo 1 || echo 0)" \
		"$([ -z "$HOOK_FAIL" ] && echo '补丁分支全部匹配' || echo "不匹配：$HOOK_FAIL")"
fi

# --- bootmeta ------------------------------------------------------------
BM_PRESENT=0; BM_VALID=0; BM_TRIES=0; BM_MAX=0; BM_FLAGS=0; BM_SEQ=0
BM_CRC_OK=0; BM_FORCE=0; BM_REQUEST=0
BM_OFF="$(sg350h_bootmeta_off 2>/dev/null)"
if sg350h_bootmeta_refresh; then
	add_check "bootmeta" "$BM_VALID" \
		"$([ "$BM_VALID" = 1 ] && echo "tries=$BM_TRIES/$BM_MAX flags=$BM_FLAGS seq=$BM_SEQ" || echo '无效或空白（zxboot 会重新初始化）')"
else
	add_check "bootmeta" 0 "引导计数块无法读取"
fi

# --- recovery slot -------------------------------------------------------
REC_DEV="$(sg350h_mtd_dev recovery 2>/dev/null)"
REC_SIZE="$(sg350h_mtd_attr recovery size 2>/dev/null)"
SLOT_FIT_OK=0
SLOT_HDR_CRC_OK=0
SLOT_USED=0
if [ -n "$REC_DEV" ] && [ -c "$REC_DEV" ] && read_page "$REC_DEV" 0 "$TMPD/r0"; then
	[ "$(hex_bytes "$TMPD/r0" $((0x1e0)) 4)" = "d00dfeed" ] && SLOT_FIT_OK=1
	SLOT_USED="$(le32 "$TMPD/r0" $((0x68)))"
	# Vendor header CRC32 covers 0x14..0x110 and is stored at 0x110.
	hdr_crc="$(sg350h_crc32 "$TMPD/r0" $((0x14)) $((0xfc)))"
	stored_crc="$(sg350h_u32le_hex "$TMPD/r0" $((0x110)))"
	[ -n "$hdr_crc" ] && [ "$hdr_crc" = "$stored_crc" ] && SLOT_HDR_CRC_OK=1
	case "$SLOT_USED" in
	''|*[!0-9]*) SLOT_USED=0 ;;
	esac
	if [ "$SLOT_USED" -lt 4096 ] || [ "$SLOT_USED" -gt "${REC_SIZE:-0}" ]; then
		SLOT_USED=0
	else
		SLOT_USED=$(( (SLOT_USED + 2047) / 2048 * 2048 ))
	fi
	add_check "recovery-slot" "$SLOT_FIT_OK" \
		"$([ "$SLOT_FIT_OK" = 1 ] && echo "FIT 镜像 $(sg350h_human_size "$SLOT_USED") / $(sg350h_human_size "${REC_SIZE:-0}")" || echo '恢复分区内没有 FIT 镜像')"
	add_check "recovery-header" "$SLOT_HDR_CRC_OK" \
		"$([ "$SLOT_HDR_CRC_OK" = 1 ] && echo '厂商标头 CRC32 通过' || echo '厂商标头 CRC32 不匹配')"
else
	add_check "recovery-slot" 0 "未找到 recovery 分区（仍是旧的 211 MiB 布局？）"
	add_check "recovery-header" 0 "恢复分区无法读取"
fi

rm -rf "$TMPD"

if [ "$JSON" = 1 ]; then
	printf '{"ok":%s,"board":"%s","board_label":"%s","board_name":"%s","kernel":"%s","initramfs":%s,' \
		"$([ "$overall_ok" = 1 ] && echo true || echo false)" \
		"$(sg350h_json_escape "${BOARD:-unknown}")" \
		"$BOARD_LABEL" "$(sg350h_json_escape "$BOARD_NAME")" \
		"$(sg350h_json_escape "$(uname -r)")" \
		"$(sg350h_is_initramfs && echo true || echo false)"
	printf '"boot":{"dev":"%s","size":%s,"erasesize":%s,"magic_ok":%s,"version":"%s","version_ok":%s,"cave_ok":%s,"hooks":[%s]},' \
		"${BOOT_DEV:-}" "${BOOT_SIZE:-0}" "${BOOT_ERASE:-0}" \
		"$([ "$BOOT_MAGIC_OK" = 1 ] && echo true || echo false)" \
		"$(sg350h_json_escape "$BOOT_VERSION")" \
		"$([ "$BOOT_VERSION_OK" = 1 ] && echo true || echo false)" \
		"$([ "$BOOT_CAVE_OK" = 1 ] && echo true || echo false)" \
		"$HOOK_JSON"
	printf '"bootmeta":{"offset":"%s","present":%s,"valid":%s,"tries":%s,"max_tries":%s,"flags":%s,"seq":%s,"crc_ok":%s,"force_recovery":%s,"request_recovery":%s},' \
		"${BM_OFF:-unknown}" \
		"$([ "$BM_PRESENT" = 1 ] && echo true || echo false)" \
		"$([ "$BM_VALID" = 1 ] && echo true || echo false)" \
		"${BM_TRIES:-0}" "${BM_MAX:-0}" "${BM_FLAGS:-0}" "${BM_SEQ:-0}" \
		"$([ "$BM_CRC_OK" = 1 ] && echo true || echo false)" \
		"$([ "$BM_FORCE" = 1 ] && echo true || echo false)" \
		"$([ "$BM_REQUEST" = 1 ] && echo true || echo false)"
	printf '"recovery":{"dev":"%s","size":%s,"size_human":"%s","fit_ok":%s,"used":%s,"used_human":"%s","header_crc_ok":%s},' \
		"${REC_DEV:-}" "${REC_SIZE:-0}" "$(sg350h_human_size "${REC_SIZE:-0}")" \
		"$([ "$SLOT_FIT_OK" = 1 ] && echo true || echo false)" \
		"$SLOT_USED" "$(sg350h_human_size "$SLOT_USED")" \
		"$([ "$SLOT_HDR_CRC_OK" = 1 ] && echo true || echo false)"
	printf '"checks":[%s]}\n' "$CHECK_JSON"
	exit 0
fi

# --- human readable ------------------------------------------------------
echo "board:      $BOARD_LABEL ($BOARD_NAME)"
echo "kernel:     $(uname -r)  [$(sg350h_is_initramfs && echo initramfs || echo normal-boot)]"
echo "boot:       ${BOOT_DEV:-none} ${BOOT_SIZE:-0} B  magic=$([ "$BOOT_MAGIC_OK" = 1 ] && echo ok || echo BAD)  version=${BOOT_VERSION:-none} ($([ "$BOOT_VERSION_OK" = 1 ] && echo ok || echo BAD))"
echo "cave/hooks: cave=$([ "$BOOT_CAVE_OK" = 1 ] && echo ok || echo BAD)  hooks=$([ -z "$HOOK_FAIL" ] && echo ok || echo "BAD($HOOK_FAIL)")"
echo "bootmeta:   ${BM_OFF:-?} present=$BM_PRESENT valid=$BM_VALID tries=$BM_TRIES/$BM_MAX flags=$BM_FLAGS seq=$BM_SEQ force=$BM_FORCE request=$BM_REQUEST"
echo "recovery:   ${REC_DEV:-none} cap=$(sg350h_human_size "${REC_SIZE:-0}") used=$(sg350h_human_size "$SLOT_USED") fit=$([ "$SLOT_FIT_OK" = 1 ] && echo ok || echo BAD) hdrcrc=$([ "$SLOT_HDR_CRC_OK" = 1 ] && echo ok || echo BAD)"

if [ "$overall_ok" = 1 ]; then
	echo "result:     OK"
	exit 0
fi
echo "result:     FAIL"
exit 1
