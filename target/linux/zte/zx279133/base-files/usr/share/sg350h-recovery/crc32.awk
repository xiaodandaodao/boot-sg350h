# SPDX-License-Identifier: GPL-2.0-only
# POSIX awk CRC32 (IEEE 802.3, same polynomial/init/final as zlib.crc32 and
# U-Boot crc32(0, buf, len)).  Busybox awk has no bitwise operators, so AND/XOR
# are emulated arithmetically; inputs are tiny (32 B bootmeta, env header).
#
# Usage: od -An -v -tu1 FILE | awk -f crc32.awk   -> prints 8 lowercase hex digits

function band(a, b,   r, p, i) {
	r = 0; p = 1
	for (i = 0; i < 32; i++) {
		if (a % 2 == 1 && b % 2 == 1) r += p
		a = int(a / 2); b = int(b / 2); p *= 2
	}
	return r
}

function bxor(a, b,   r, p, i) {
	r = 0; p = 1
	for (i = 0; i < 32; i++) {
		if ((a % 2) != (b % 2)) r += p
		a = int(a / 2); b = int(b / 2); p *= 2
	}
	return r
}

function hex8(v,   s, i, d) {
	s = ""
	for (i = 0; i < 8; i++) {
		d = v % 16
		s = substr("0123456789abcdef", int(d) + 1, 1) s
		v = int(v / 16)
	}
	return s
}

{ for (i = 1; i <= NF; i++) buf[++n] = $i }

END {
	crc = 4294967295
	for (i = 1; i <= n; i++) {
		crc = bxor(crc, buf[i])
		for (j = 0; j < 8; j++) {
			if (crc % 2 == 1) crc = bxor(int(crc / 2), 3988292384)
			else crc = int(crc / 2)
		}
	}
	print hex8(bxor(crc, 4294967295))
}