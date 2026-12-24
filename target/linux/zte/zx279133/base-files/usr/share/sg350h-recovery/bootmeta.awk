# SPDX-License-Identifier: GPL-2.0-only
# Decode the first 32 bytes of a zxboot bootmeta page into shell assignments.
#
# Usage: od -An -v -tu1 -N 32 FILE | awk -f bootmeta.awk
#
# Layout (little endian, see docs/sg350h-recovery.md 2.3):
#   0x00 char[4] magic "SGRC"   0x04 u16 version   0x06 u16 max_tries
#   0x08 u32 tries              0x0c u32 flags     0x10 u32 seq
#   0x14 8 B reserved           0x1c u32 crc32 over 0x00..0x1b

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

function le32(b1, b2, b3, b4) {
	return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
}

{ for (i = 1; i <= NF; i++) b[++n] = $i }

END {
	if (n < 32) {
		print "BM_PRESENT=0"
		print "BM_VALID=0"
		exit
	}
	magic = sprintf("%c%c%c%c", b[1], b[2], b[3], b[4])
	ver = b[5] + b[6] * 256
	maxt = b[7] + b[8] * 256
	tries = le32(b[9], b[10], b[11], b[12])
	flags = le32(b[13], b[14], b[15], b[16])
	seq = le32(b[17], b[18], b[19], b[20])
	stored = le32(b[29], b[30], b[31], b[32])

	crc = 4294967295
	for (i = 1; i <= 28; i++) {
		crc = bxor(crc, b[i])
		for (j = 0; j < 8; j++) {
			if (crc % 2 == 1) crc = bxor(int(crc / 2), 3988292384)
			else crc = int(crc / 2)
		}
	}
	crc = bxor(crc, 4294967295)

	crc_ok = (crc == stored) ? 1 : 0
	valid = (magic == "SGRC" && ver == 1 && maxt >= 1 && maxt <= 10 && crc_ok) ? 1 : 0

	printf "BM_PRESENT=1\n"
	printf "BM_MAGIC=%s\n", (magic == "SGRC" ? "SGRC" : "bad")
	printf "BM_VERSION=%d\n", ver
	printf "BM_MAX=%d\n", maxt
	printf "BM_TRIES=%d\n", tries
	printf "BM_FLAGS=%d\n", flags
	printf "BM_SEQ=%d\n", seq
	printf "BM_CRC=%s\n", hex8(crc)
	printf "BM_CRC_STORED=%s\n", hex8(stored)
	printf "BM_CRC_OK=%d\n", crc_ok
	printf "BM_VALID=%d\n", valid
	printf "BM_FORCE=%d\n", band(flags, 1)
	printf "BM_REQUEST=%d\n", int(band(flags, 2) / 2)
}