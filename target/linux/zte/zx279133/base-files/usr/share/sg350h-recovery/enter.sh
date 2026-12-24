#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Enter the ZX279133 Web recovery environment (SG350H / SK-D840N).
# Invoked from /etc/init.d/sg350h-recovery late in boot when running from an
# initramfs. Configures a minimal LAN + DHCP + static uhttpd serving
# /www/recovery. Idempotent: safe to re-run.

. /usr/share/sg350h-recovery/common.sh

mkdir -p "$SG350H_RECOVERY_TMP"

log() {
	echo "[sg350h-recovery] $*"
	echo "[sg350h-recovery] $*" >> "$SG350H_RECOVERY_TMP/enter.log" 2>/dev/null
}

wait_lan_addr() {
	local i=0
	while [ "$i" -lt 15 ]; do
		if ip -4 addr show 2>/dev/null | grep -q 'inet 192\.168\.1\.1/'; then
			return 0
		fi
		sleep 1
		i=$((i + 1))
	done
	return 1
}

fallback_lan() {
	log "default network config not ready; applying raw br-lan fallback on lan1..lan4"
	ip link add name br-lan type bridge 2>/dev/null || true
	for p in lan1 lan2 lan3 lan4; do
		[ -e "/sys/class/net/$p" ] || continue
		ip link set "$p" master br-lan 2>/dev/null || true
		ip link set "$p" up 2>/dev/null || true
	done
	ip addr add 192.168.1.1/24 dev br-lan 2>/dev/null || true
	ip link set br-lan up 2>/dev/null || true
}

start_dhcp() {
	[ -x /usr/sbin/dnsmasq ] || { log "dnsmasq missing; DHCP not started"; return 0; }

	/etc/init.d/dnsmasq stop 2>/dev/null || true
	cat > "$SG350H_RECOVERY_TMP/dnsmasq.conf" <<-'EOF'
		interface=br-lan
		bind-interfaces
		dhcp-range=192.168.1.100,192.168.1.249,255.255.255.0,12h
		dhcp-option=option:router,192.168.1.1
		dhcp-option=option:dns-server,192.168.1.1
		dhcp-authoritative
		no-resolv
		no-hosts
		log-facility=/tmp/sg350h-recovery/dnsmasq.log
	EOF
	/usr/sbin/dnsmasq --conf-file="$SG350H_RECOVERY_TMP/dnsmasq.conf" \
		--pid-file="$SG350H_RECOVERY_TMP/dnsmasq.pid" &
	log "dnsmasq started on br-lan (192.168.1.100-249)"
}

start_web() {
	/etc/init.d/uhttpd stop 2>/dev/null || true
	cat > /etc/config/uhttpd <<-'EOF'
		config uhttpd 'recovery'
			list listen_http '0.0.0.0:80'
			option home '/www/recovery'
			option cgi_prefix '/cgi-bin'
			option script_timeout '600'
			option network_timeout '600'
			option http_keepalive '0'
			option no_dirlists '1'
			option rfc1918_filter '0'
	EOF
	/etc/init.d/uhttpd start 2>/dev/null || {
		log "uhttpd service start failed; trying direct spawn"
		/usr/sbin/uhttpd -f -h /www/recovery -x /cgi-bin -p 0.0.0.0:80 \
			-t 600 -T 600 >/dev/null 2>&1 &
	}
	log "uhttpd started: http://192.168.1.1/"
}

start() {
	sg350h_is_recovery || return 0

	# Keep recovery self-contained: no firewall, no conflicting DNS/uhttpd.
	/etc/init.d/firewall stop 2>/dev/null || true

	if ! wait_lan_addr; then
		fallback_lan
	fi

	start_dhcp
	start_web

	echo "time=$(date +%s)" > "$SG350H_RECOVERY_ACTIVE"
	log "recovery environment ready (board=$(sg350h_board_label), mode=initramfs)"
}
