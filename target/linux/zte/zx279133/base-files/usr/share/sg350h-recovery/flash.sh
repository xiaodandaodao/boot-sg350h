#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Flash an uploaded sysupgrade image from the ZX279133 recovery environment.
# Runs detached from the CGI; appends progress to /tmp/sg350h-recovery/flash.log.

. /usr/share/sg350h-recovery/common.sh

mkdir -p "$SG350H_RECOVERY_TMP"
LOG="$SG350H_RECOVERY_LOG"
IMG="${1:-$SG350H_RECOVERY_UPLOAD}"

cleanup() {
	rm -f "$SG350H_RECOVERY_TMP/flashing"
}
trap cleanup EXIT

log() {
	echo "[$(date +%H:%M:%S)] $*" >> "$LOG"
}

: > "$LOG"
log "=== $(sg350h_board_label) recovery flash ==="
log "image: $IMG"

if [ ! -s "$IMG" ]; then
	log "ERROR: image missing or empty"
	exit 1
fi

SIZE="$(wc -c < "$IMG" | tr -d ' ')"
SHA="$(sha256sum "$IMG" | awk '{ print $1 }')"
log "size: $SIZE bytes"
log "sha256: $SHA"

if [ ! -x /sbin/sysupgrade ]; then
	log "ERROR: /sbin/sysupgrade not found in recovery rootfs"
	exit 1
fi

# ZWRT's sysupgrade (platform.sh) validates the tar/board/kernel slot and
# writes kernel1 + UBI. -n keeps this a clean "rescue" flash without pulling
# config from a possibly broken system.
log "calling: sysupgrade -n $IMG"
/sbin/sysupgrade -n "$IMG" >> "$LOG" 2>&1
RC=$?
log "sysupgrade exit code: $RC"

if [ "$RC" -ne 0 ]; then
	log "ERROR: sysupgrade failed; system NOT rebooted"
	exit "$RC"
fi

log "flash completed successfully; clearing zxboot bootmeta boot counter"
if sg350h_bootmeta_clear; then
	log "bootmeta cleared (next boot starts with tries=0)"
else
	log "WARNING: failed to clear bootmeta; patched zxboot will fall back to recovery after max tries"
fi

log "syncing and rebooting in 2s"
sync
sleep 2
log "=== rebooting ==="
reboot
