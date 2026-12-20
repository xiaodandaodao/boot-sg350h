// SPDX-License-Identifier: GPL-2.0-only
// Skyworth SK-D840N zxboot stage-2 recovery hooks.
//
// Target: U-Boot 2021.01-svn308776 (SK-D840N, stage1/stage2 stock hashes in
// zxboot_patch.py). The U-Boot proper is linked at 0x88000000 while its file
// image starts at 0x20000 (VA = file_offset + 0x87fe0000), unlike SG350H.
// Injected into the 0x600-byte FF cave at file 0x20200..0x20800
// (linear VA 0x88000200..0x88000800).
//
// All external calls use section-relative absolute expressions, resolved by
// the build script to PC-relative BL instructions.

.set CAVE_LIN,       0x88000200
.set mtd_read_off,   0x88049144 - CAVE_LIN
.set mtd_write_off,  0x880491cc - CAVE_LIN
.set run_cmd_off,    0x88012094 - CAVE_LIN
.set crc32_off,      0x88063d20 - CAVE_LIN
.set memset_off,     0x880653e0 - CAVE_LIN
.set strlen_off,     0x88065304 - CAVE_LIN
.set memcpy_off,     0x88065458 - CAVE_LIN
.set printf_off,     0x8806677c - CAVE_LIN

.set BOOTMETA_OFF,   0x1a0000

.text
.global hook_slot
.global hook_stash
.global hook_bootargs

// Replaces zxboot instruction at file 0x62d90: ldr x21,[x29,#0xa8]
// Reads bootmeta (boot partition block 13 @ 0x1a0000), checks RESET key
// (gpio0.0 active low), selects slot 0 (recovery) or 1 (normal), maintains
// boot tries, then restores x21 from [x29,#0xa8].
hook_slot:
	sub	sp, sp, #0x900
	stp	x20, x21, [sp, #0x00]
	stp	x22, x23, [sp, #0x10]
	stp	x24, x25, [sp, #0x20]
	stp	x26, x27, [sp, #0x30]
	stp	x28, x30, [sp, #0x40]

	add	x19, sp, #0x80

	adr	x0, str_boot
	movz	w1, #0x1a, lsl #16
	mov	w2, #0x40
	mov	x3, x19
	bl	(mtd_read_off - .)
	cbnz	w0, .Lmeta_invalid

	ldr	w0, [x19]
	movz	w1, #0x4753
	movk	w1, #0x4352, lsl #16
	cmp	w0, w1
	b.ne	.Lmeta_invalid

	ldrh	w0, [x19, #4]
	cmp	w0, #1
	b.ne	.Lmeta_invalid
	ldrh	w0, [x19, #6]
	cmp	w0, #1
	b.lo	.Lmeta_invalid
	cmp	w0, #10
	b.hi	.Lmeta_invalid

	mov	w0, #0
	mov	x1, x19
	mov	w2, #0x1c
	bl	(crc32_off - .)
	ldr	w1, [x19, #0x1c]
	cmp	w0, w1
	b.ne	.Lmeta_invalid
	mov	w21, #1
	b	.Lmeta_ok

.Lmeta_invalid:
	mov	w21, #0
	movz	w0, #0x4753
	movk	w0, #0x4352, lsl #16
	str	w0, [x19]
	mov	w0, #1
	strh	w0, [x19, #4]
	mov	w0, #3
	strh	w0, [x19, #6]
	str	wzr, [x19, #8]
	str	wzr, [x19, #0xc]
	mov	w0, #1
	str	w0, [x19, #0x10]
	str	wzr, [x19, #0x14]
	str	wzr, [x19, #0x18]

.Lmeta_ok:
	bl	.Lcheck_reset
	mov	w22, w0
	mov	w23, #0
	cbz	w22, .Lcheck_meta
	b	.Lrecover_clear

.Lcheck_meta:
	cbz	w21, .Lnormal_newmeta
	ldr	w0, [x19, #0xc]
	tst	w0, #3
	b.ne	.Lrecover_clear
	ldr	w0, [x19, #8]
	ldrh	w1, [x19, #6]
	cmp	w0, w1
	b.hs	.Lrecover_clear

	add	w0, w0, #1
	str	w0, [x19, #8]
	ldr	w0, [x19, #0x10]
	add	w0, w0, #1
	str	w0, [x19, #0x10]
	bl	.Lupdate_crc
	add	x0, sp, #0x100
	bl	.Lwrite_meta
	mov	w23, #0
	b	.Ldecided

.Lnormal_newmeta:
	mov	w0, #1
	str	w0, [x19, #8]
	str	w0, [x19, #0x10]
	bl	.Lupdate_crc
	add	x0, sp, #0x100
	bl	.Lwrite_meta
	mov	w23, #0
	b	.Ldecided

.Lrecover_clear:
	cbz	w21, .Ldecided_recover
	str	wzr, [x19, #8]
	str	wzr, [x19, #0xc]
	ldr	w0, [x19, #0x10]
	add	w0, w0, #1
	str	w0, [x19, #0x10]
	bl	.Lupdate_crc
	add	x0, sp, #0x100
	bl	.Lwrite_meta
.Ldecided_recover:
	mov	w23, #1

.Ldecided:
	eor	w20, w23, #1
	adr	x0, str_log_slot
	mov	w1, w20
	mov	w2, w22
	mov	w3, w21
	bl	(printf_off - .)

	mov	w19, w20
	ldp	x28, x30, [sp, #0x40]
	ldp	x26, x27, [sp, #0x30]
	ldp	x24, x25, [sp, #0x20]
	ldp	x22, x23, [sp, #0x10]
	ldp	x20, x21, [sp, #0x00]
	add	sp, sp, #0x900
	ldr	x21, [x29, #0xa8]
	ret

// Save updated bootmeta (x19) to NAND block 13 using a 2048-byte page buffer.
// x0 = page buffer (0x800 bytes, 16-byte aligned).
.Lwrite_meta:
	sub	sp, sp, #0x20
	stp	x30, x0, [sp]
	mov	w1, #0xff
	mov	x2, #0x800
	bl	(memset_off - .)
	ldr	x0, [sp, #8]
	ldp	x1, x2, [x19]
	stp	x1, x2, [x0]
	ldp	x1, x2, [x19, #0x10]
	stp	x1, x2, [x0, #0x10]

	adr	x0, str_cmd_erase
	mov	w1, #0
	bl	(run_cmd_off - .)
	cbnz	w0, .Lwrite_done

	adr	x0, str_boot
	movz	w1, #0x1a, lsl #16
	mov	w2, #0x800
	ldr	x3, [sp, #8]
	bl	(mtd_write_off - .)

.Lwrite_done:
	ldp	x30, x0, [sp]
	add	sp, sp, #0x20
	ret

.Lupdate_crc:
	sub	sp, sp, #0x10
	str	x30, [sp]
	mov	w0, #0
	mov	x1, x19
	mov	w2, #0x1c
	bl	(crc32_off - .)
	str	w0, [x19, #0x1c]
	ldr	x30, [sp]
	add	sp, sp, #0x10
	ret

// Returns 1 if RESET (gpio0.0, active low) is held after ~200ms debounce.
// Same ZX279133 pinctrl/gpio register layout as SG350H.
.Lcheck_reset:
	movz	x1, #0x10e2, lsl #16
	ldr	w2, [x1]
	movz	w3, #0x6000, lsl #16
	bic	w2, w2, w3
	movz	w3, #0x2000, lsl #16
	orr	w2, w2, w3
	str	w2, [x1]

	movz	x1, #0x10d1, lsl #16
	ldrh	w2, [x1]
	mov	w3, #1
	bic	w2, w2, w3
	strh	w2, [x1]
	ldrh	w2, [x1, #0x14]
	tbnz	w2, #0, .Lnot_pressed

	mrs	x4, cntfrq_el0
	mrs	x5, cntpct_el0
	mov	x6, #5
	udiv	x4, x4, x6
	cbz	x4, .Lnot_pressed
	add	x4, x5, x4
.Lwait_loop:
	mrs	x5, cntpct_el0
	cmp	x5, x4
	b.lo	.Lwait_loop
	ldrh	w2, [x1, #0x14]
	tbnz	w2, #0, .Lnot_pressed
	mov	w0, #1
	ret
.Lnot_pressed:
	mov	w0, #0
	ret

// Replaces zxboot instruction at file 0x63140: mov x19, x0
// x19 still holds the final slot index here (0 recovery / 1 normal), before
// the stock code reuses x19 for env_get()/format-string temporaries. Stash it
// in the otherwise-unused stack slot [x29,#0x90] for hook_bootargs.
hook_stash:
	str	w19, [x29, #0x90]
	mov	x19, x0
	ret

// Replaces zxboot instruction at file 0x631d0: add x1,x29,#0x118
// Appends sg350h.recovery=1 when the final selected slot is 0 (recovery),
// preserving original x0/x19 and setting x1 to the bootargs buffer.
hook_bootargs:
	sub	sp, sp, #0x30
	stp	x30, x19, [sp, #0x00]
	str	x20, [sp, #0x10]

	ldr	w20, [x29, #0x90]
	cbnz	w20, .Lba_skip
	add	x0, x29, #0x118
	bl	(strlen_off - .)
	mov	w20, w0
	cmp	w20, #0xec
	b.hi	.Lba_skip
	add	x0, x29, #0x118
	add	x0, x0, x20
	adr	x1, str_recovery_arg
	mov	w2, #20
	bl	(memcpy_off - .)

.Lba_skip:
	ldr	x20, [sp, #0x10]
	ldp	x30, x19, [sp, #0x00]
	add	sp, sp, #0x30
	add	x1, x29, #0x118
	ret

.balign 4
str_boot:
	.asciz "boot"
str_cmd_erase:
	.asciz "mtd erase boot 0x1a0000 0x20000"
str_recovery_arg:
	.asciz " sg350h.recovery=1 "
str_log_slot:
	.asciz "sk-d840n-recovery: boot kernel%d (reset=%d meta=%d)\n"