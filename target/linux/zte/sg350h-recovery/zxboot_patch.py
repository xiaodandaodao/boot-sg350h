#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""SG350H zxboot patch / bootmeta helper (offline only).

Works on the 2 MiB `boot` MTD dump (/dev/mtd0) of STAR SG350H (ZX279133,
SGUV2.0.0B07, U-Boot 2021.01).

The boot partition is a two-stage image:

    0x000000 - 0x009c80   ZXIC BootROM header + first-stage BTL (serial CLI)
    0x009c80 - 0x020000   zero padding
    0x020000 - 0x0d1630   U-Boot proper (entry 0x20028, text 0x20800)
    0x0201f8 - 0x020800   FF cave inside U-Boot proper (stage-2 code lives here)
    0x0d1600 - 0x0d160c   U-Boot version string (SGUV2.0.0B07 -> B08 marker)
    0x0d1630 - 0x0e0000   free tail of erase block 6
    0x0e0000 - 0x100000   block 7  : reserved (legacy stage-1 idea, unused)
    0x160000 - 0x180000   block 11 : bootmeta block (128 KiB erase block)
    0x180000 - 0x1a0000   block 12 : U-Boot env (custom CRC, do not touch)
    0x1a0000 - 0x200000   blocks 13-15: zeroed reserve

Stage 2 patches three erase blocks of the stock image:
  - block 1: inject code into the U-Boot FF cave (file 0x20200..0x20800)
  - block 3: replace two instructions with BLs into the cave
             (0x620dc slot selection hook, 0x624b4 bootargs hook)
  - block 6: bump version marker B07 -> B08 so the image is identifiable

This tool only manipulates offline image files; it never flashes anything.
"""

import argparse
import binascii
import hashlib
import json
import re
import struct
import sys
from pathlib import Path

BOOT_SIZE = 0x200000
BLOCK_SIZE = 0x20000

UBOOT_END = 0x0D1630
FREE_TAIL_START = 0x0D1630
FREE_TAIL_END = 0x0E0000

CAVE_OFF = 0x020200
CAVE_SIZE = 0x000600  # file 0x20200..0x20800 (linear 0x88020200..0x88020800)
CAVE_END = CAVE_OFF + CAVE_SIZE

HOOK_SLOT_OFF = 0x0620DC
HOOK_BOOTARGS_OFF = 0x0624B4
HOOK_SLOT_STOCK = bytes.fromhex("b64b40f9")      # ldr x22, [x29, #0x90]
HOOK_BOOTARGS_STOCK = bytes.fromhex("a1030491")  # add x1, x29, #0x100
UBOOT_VA_BASE = 0x88000000

PATCH_CODE_OFF = 0x0E0000  # legacy block 7, unused by stage 2
PATCH_CODE_SIZE = 0x20000
BOOTMETA_OFF = 0x160000
BOOTMETA_SIZE = 0x20000  # block 11
ENV_OFF = 0x180000
ENV_SIZE = 0x20000  # block 12
ZERO_RESERVE_OFF = 0x1A0000

BOOTROM_HEADER_MAGIC = b"0001ZXIC"
VERSION_STRING_OFF = 0x0D1600
VERSION_STRING_LEN = 12  # "SGUV2.0.0B07"
VERSION_STOCK = b"SGUV2.0.0B07"
VERSION_STAGE2 = b"SGUV2.0.0B08"
IMAGE_LEN_OFF = 0x0D1624  # little-endian u32, == UBOOT_END in stock dump
STOCK_SHA256 = "11076f1d21a6fb259df8e153a1e97e9de07967bfdc64c16945f637413df97a2f"

STAGE2_HOOKS = {
    "slot_select": (HOOK_SLOT_OFF, 0x0624B4),
    "bootargs": (HOOK_BOOTARGS_OFF, 0x0624B4),
}

BOOTMETA_MAGIC = b"SGRC"
BOOTMETA_VERSION = 1
BOOTMETA_FORMAT = "<4sHHIII8sI"  # magic, ver, max_tries, tries, flags, seq, rsvd, crc32
BOOTMETA_STRUCT_SIZE = struct.calcsize(BOOTMETA_FORMAT)
BOOTMETA_FLAG_FORCE_RECOVERY = 1 << 0
BOOTMETA_FLAG_RECOVERY_REQUEST = 1 << 1

SELF_DIR = Path(__file__).resolve().parent
DEFAULT_BLOB = SELF_DIR / "zxboot_stage2.bin"
DEFAULT_MAP = SELF_DIR / "zxboot_stage2.json"


def die(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    raise SystemExit(2)


def load_boot(path: Path) -> bytearray:
    data = bytearray(path.read_bytes())
    if len(data) != BOOT_SIZE:
        die(f"{path}: expected {BOOT_SIZE} bytes (2 MiB boot mtd), got {len(data)}")
    if BOOTROM_HEADER_MAGIC not in data[:0x200]:
        print("warning: ZXIC BootROM magic not found in first 512 bytes", file=sys.stderr)
    return data


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def find_version(data: bytes) -> tuple[int, bytes] | tuple[None, None]:
    m = re.search(rb"SGUV[0-9A-Za-z._-]{4,15}", data[UBOOT_END - 0x100 : UBOOT_END])
    if not m:
        return None, None
    return UBOOT_END - 0x100 + m.start(), m.group(0)


def region_all_ff(data: bytes, off: int, size: int) -> bool:
    return all(b == 0xFF for b in data[off : off + size])


def region_nonzero_count(data: bytes, off: int, size: int) -> int:
    return sum(1 for b in data[off : off + size] if b != 0)


def crc32_u32(data: bytes) -> int:
    return binascii.crc32(data) & 0xFFFFFFFF


def pack_bootmeta(
    tries: int = 0,
    max_tries: int = 3,
    flags: int = 0,
    seq: int = 0,
    size: int = BOOTMETA_SIZE,
) -> bytes:
    if not (0 <= max_tries <= 0xFFFF):
        die("max_tries must fit in u16")
    if size < BOOTMETA_STRUCT_SIZE:
        die(f"bootmeta size must be at least {BOOTMETA_STRUCT_SIZE} bytes")
    body = struct.pack(
        "<4sHHIII8s",
        BOOTMETA_MAGIC,
        BOOTMETA_VERSION,
        max_tries,
        tries & 0xFFFFFFFF,
        flags & 0xFFFFFFFF,
        seq & 0xFFFFFFFF,
        b"\x00" * 8,
    )
    block = bytearray(b"\xFF" * size)
    block[: len(body)] = body
    block[len(body) : len(body) + 4] = struct.pack("<I", crc32_u32(body))
    return bytes(block)


def parse_bootmeta(buf: bytes) -> dict:
    if len(buf) < BOOTMETA_STRUCT_SIZE:
        die("bootmeta buffer too small")
    magic, ver, max_tries, tries, flags, seq, rsvd, crc = struct.unpack_from(
        BOOTMETA_FORMAT, buf, 0
    )
    body = buf[:BOOTMETA_STRUCT_SIZE - 4]
    calc = crc32_u32(body)
    return {
        "magic": magic,
        "version": ver,
        "max_tries": max_tries,
        "tries": tries,
        "flags": flags,
        "seq": seq,
        "reserved": rsvd,
        "crc_stored": crc,
        "crc_calc": calc,
        "crc_ok": magic == BOOTMETA_MAGIC and crc == calc,
    }


def encode_bl(pc: int, target: int) -> bytes:
    if target % 4 or pc % 4:
        die("unaligned BL target")
    disp = target - pc
    if not (-(1 << 27) <= disp < (1 << 27)):
        die(f"BL target out of range: {pc:#x} -> {target:#x}")
    return struct.pack("<I", 0x94000000 | ((disp >> 2) & 0x03FFFFFF))


# ---------------------------------------------------------------------------
# ELF64 flat-binary extraction for zxboot_stage2.S
# ---------------------------------------------------------------------------

def _elf_sections(d: bytes) -> tuple[list[dict], bytes]:
    if d[:4] != b"\x7fELF" or d[4] != 2 or d[5] != 1:
        die("not a little-endian ELF64 object")
    e_shoff = struct.unpack_from("<Q", d, 0x28)[0]
    e_shentsize = struct.unpack_from("<H", d, 0x3A)[0]
    e_shnum = struct.unpack_from("<H", d, 0x3C)[0]
    e_shstrndx = struct.unpack_from("<H", d, 0x3E)[0]
    secs = []
    for i in range(e_shnum):
        o = e_shoff + i * e_shentsize
        name, typ, flags, addr, off, size, link, info, align, entsize = struct.unpack_from(
            "<IIQQQQIIQQ", d, o
        )
        secs.append(
            dict(
                name=name, typ=typ, flags=flags, addr=addr, off=off,
                size=size, link=link, info=info, align=align, entsize=entsize,
            )
        )
    shstr = secs[e_shstrndx]
    for s in secs:
        end = d.index(b"\0", shstr["off"] + s["name"])
        s["sname"] = d[shstr["off"] + s["name"] : end].decode()
    return secs, d[shstr["off"] : shstr["off"] + shstr["size"]]


def _elf_symbols(d: bytes, secs: list[dict]) -> dict[str, int]:
    symtab = next((s for s in secs if s["sname"] == ".symtab"), None)
    strtab = next((s for s in secs if s["sname"] == ".strtab"), None)
    syms: dict[str, int] = {}
    if not symtab or not strtab:
        return syms
    for i in range(symtab["size"] // 24):
        o = symtab["off"] + i * 24
        st_name, _info, _other, _shndx, st_value, _size = struct.unpack_from(
            "<IBBHQQ", d, o
        )
        if not st_name:
            continue
        end = d.index(b"\0", strtab["off"] + st_name)
        name = d[strtab["off"] + st_name : end].decode()
        syms[name] = st_value
    return syms


def extract_text(obj_path: Path, out_bin: Path, out_map: Path) -> None:
    d = obj_path.read_bytes()
    secs, _ = _elf_sections(d)
    text = next((s for s in secs if s["sname"] == ".text"), None)
    if not text:
        die("object has no .text section")
    blob = bytearray(d[text["off"] : text["off"] + text["size"]])
    syms = _elf_symbols(d, secs)
    symtab = next((s for s in secs if s["sname"] == ".symtab"), None)

    for s in secs:
        if not s["sname"].startswith(".rela"):
            continue
        for i in range(s["size"] // 24):
            o = s["off"] + i * 24
            r_offset, r_info, r_addend = struct.unpack_from("<QQq", d, o)
            r_type = r_info & 0xFFFFFFFF
            r_sym = r_info >> 32
            symval = 0
            if symtab and r_sym:
                o2 = symtab["off"] + r_sym * 24
                _n, _i, _o, _sh, st_value, _sz = struct.unpack_from("<IBBHQQ", d, o2)
                symval = st_value
            target = symval + r_addend
            if r_type in (282, 283):  # R_AARCH64_JUMP26 / CALL26
                if r_offset % 4 or target % 4:
                    die(f"unaligned branch relocation at {r_offset:#x}")
                disp = (target - r_offset) >> 2
                if not (-(1 << 25) <= disp < (1 << 25)):
                    die(f"branch relocation out of range at {r_offset:#x} -> {target:#x}")
                ins = struct.unpack_from("<I", blob, r_offset)[0]
                ins = (ins & 0xFC000000) | (disp & 0x03FFFFFF)
                struct.pack_into("<I", blob, r_offset, ins)
            else:
                die(f"unsupported relocation type {r_type} at {r_offset:#x}")

    for sym in ("hook_slot", "hook_bootargs"):
        if sym not in syms:
            die(f"missing symbol {sym} in object")
        if syms[sym] % 4:
            die(f"symbol {sym} not 4-byte aligned")
        if not (0 <= syms[sym] < len(blob)):
            die(f"symbol {sym} outside .text")

    if len(blob) > CAVE_SIZE:
        die(f"stage-2 blob too large ({len(blob)} > {CAVE_SIZE})")

    out_bin.write_bytes(blob)
    out_map.write_text(json.dumps(syms, indent=2, sort_keys=True) + "\n")
    print(f"text size : {len(blob)} bytes ({len(blob):#x}), cave budget {CAVE_SIZE:#x}")
    print(f"hook_slot : +{syms['hook_slot']:#x} -> VA {UBOOT_VA_BASE + CAVE_OFF + syms['hook_slot']:#010x}")
    print(f"hook_bootargs: +{syms['hook_bootargs']:#x} -> VA {UBOOT_VA_BASE + CAVE_OFF + syms['hook_bootargs']:#010x}")
    print(f"wrote {out_bin} and {out_map}")


def load_stage2_assets(blob_path: Path, map_path: Path) -> tuple[bytes, dict[str, int]]:
    if not blob_path.is_file():
        die(f"stage-2 blob not found: {blob_path}")
    if not map_path.is_file():
        die(f"stage-2 symbol map not found: {map_path}")
    blob = blob_path.read_bytes()
    if not blob or len(blob) > CAVE_SIZE:
        die(f"invalid stage-2 blob size: {len(blob)} bytes (cave {CAVE_SIZE})")
    try:
        symbols = json.loads(map_path.read_text())
    except json.JSONDecodeError as exc:
        die(f"invalid symbol map JSON: {exc}")
    for sym in ("hook_slot", "hook_bootargs"):
        if sym not in symbols:
            die(f"symbol map missing {sym}")
    return blob, symbols


def apply_stage2(data: bytearray, blob: bytes, symbols: dict[str, int]) -> None:
    if sha256_hex(data) != STOCK_SHA256:
        die(
            "input boot dump differs from the known SGUV2.0.0B07 stock image "
            f"(sha256 {STOCK_SHA256}); refusing to guess patch offsets"
        )
    if not region_all_ff(data, CAVE_OFF, CAVE_SIZE):
        die(f"cave {CAVE_OFF:#x}..{CAVE_END:#x} is not empty FF")
    if bytes(data[VERSION_STRING_OFF : VERSION_STRING_OFF + VERSION_STRING_LEN]) != VERSION_STOCK:
        die("unexpected stock version string")
    if bytes(data[HOOK_SLOT_OFF : HOOK_SLOT_OFF + 4]) != HOOK_SLOT_STOCK:
        die(f"hook point {HOOK_SLOT_OFF:#x} does not match stock instruction")
    if bytes(data[HOOK_BOOTARGS_OFF : HOOK_BOOTARGS_OFF + 4]) != HOOK_BOOTARGS_STOCK:
        die(f"hook point {HOOK_BOOTARGS_OFF:#x} does not match stock instruction")

    data[CAVE_OFF : CAVE_OFF + len(blob)] = blob
    # Rest of cave remains FF; copy the blob explicitly so re-running is safe.
    data[CAVE_OFF + len(blob) : CAVE_END] = b"\xFF" * (CAVE_SIZE - len(blob))

    slot_target = CAVE_OFF + symbols["hook_slot"]
    bootargs_target = CAVE_OFF + symbols["hook_bootargs"]
    data[HOOK_SLOT_OFF : HOOK_SLOT_OFF + 4] = encode_bl(HOOK_SLOT_OFF, slot_target)
    data[HOOK_BOOTARGS_OFF : HOOK_BOOTARGS_OFF + 4] = encode_bl(HOOK_BOOTARGS_OFF, bootargs_target)
    data[VERSION_STRING_OFF : VERSION_STRING_OFF + VERSION_STRING_LEN] = VERSION_STAGE2


def cmd_info(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    ver_off, ver = find_version(data)
    print(f"image            : {args.dump}")
    print(f"size             : {len(data)} bytes ({len(data) // BLOCK_SIZE} x 128 KiB blocks)")
    print(f"sha256           : {sha256_hex(data)}")
    print(f"stock sha256     : {STOCK_SHA256} ({'MATCH' if sha256_hex(data) == STOCK_SHA256 else 'differs'})")
    print(f"bootrom magic    : {'yes' if BOOTROM_HEADER_MAGIC in data[:0x200] else 'no'}")
    print(f"u-boot version   : {ver.decode('ascii', 'replace') if ver else '?'} @ {hex(ver_off) if ver_off else '?'}")
    img_len = struct.unpack_from("<I", data, IMAGE_LEN_OFF)[0]
    print(f"footer len       : {hex(img_len)} (expected {hex(UBOOT_END)})")
    print(f"stage-2 cave     : {CAVE_OFF:#x}..{CAVE_END:#x} "
          f"({'FF (free)' if region_all_ff(data, CAVE_OFF, CAVE_SIZE) else 'modified/occupied'})")
    print()
    print("layout:")
    rows = [
        ("bootrom+btl", 0, 0x9C80, "ZXIC first-stage bootloader"),
        ("u-boot proper", 0x20000, UBOOT_END - 0x20000, "stock U-Boot 2021.01; cave @ 0x20200"),
        ("free tail", FREE_TAIL_START, FREE_TAIL_END - FREE_TAIL_START, "same erase block as U-Boot tail"),
        ("legacy-patch", PATCH_CODE_OFF, PATCH_CODE_SIZE, "block 7: unused by stage 2 (not executable)"),
        ("free", 0x100000, 0x60000, "blocks 8-10"),
        ("bootmeta", BOOTMETA_OFF, BOOTMETA_SIZE, "block 11: boot counter / recovery flags"),
        ("env", ENV_OFF, ENV_SIZE, "block 12: U-Boot env (never patch by hand)"),
        ("zero-reserve", ZERO_RESERVE_OFF, BOOT_SIZE - ZERO_RESERVE_OFF, "all 0x00"),
    ]
    for name, off, size, note in rows:
        if name in ("bootrom+btl", "u-boot proper"):
            state = "stock" if sha256_hex(data) == STOCK_SHA256 else "patched/custom"
        elif name == "env":
            state = f"{region_nonzero_count(data, off, ENV_SIZE)} non-zero bytes"
        elif name == "zero-reserve":
            state = "zero" if region_nonzero_count(data, off, size) == 0 else "NOT zero"
        else:
            state = "FF (free)" if region_all_ff(data, off, size) else "in use"
        print(f"  {off:#08x}-{off + size:#08x}  {name:<15} {state:<22} {note}")
    print()
    print("stage-2 hooks (file offsets / VA base 0x88000000):")
    print(f"  slot_select  @ {HOOK_SLOT_OFF:#08x} / VA {UBOOT_VA_BASE + HOOK_SLOT_OFF:#010x}")
    print(f"  bootargs     @ {HOOK_BOOTARGS_OFF:#08x} / VA {UBOOT_VA_BASE + HOOK_BOOTARGS_OFF:#010x}")
    print(f"  injected code @ {CAVE_OFF:#08x}..{CAVE_END:#08x} / VA "
          f"{UBOOT_VA_BASE + CAVE_OFF:#010x}..{UBOOT_VA_BASE + CAVE_END:#010x}")
    return 0


def cmd_parse_bootmeta(args: argparse.Namespace) -> int:
    buf = Path(args.file).read_bytes()
    meta = parse_bootmeta(buf)
    for k, v in meta.items():
        if isinstance(v, bool):
            print(f"{k:12}: {v}")
        elif isinstance(v, bytes):
            print(f"{k:12}: {v!r}")
        elif isinstance(v, int) and k != "version":
            print(f"{k:12}: {v} ({v:#x})")
        else:
            print(f"{k:12}: {v}")
    return 0 if meta["crc_ok"] else 1


def cmd_make_bootmeta(args: argparse.Namespace) -> int:
    block = pack_bootmeta(args.tries, args.max_tries, args.flags, args.seq, args.size)
    Path(args.out).write_bytes(block)
    print(f"wrote {args.out}: {len(block)} bytes, tries={args.tries}/{args.max_tries} "
          f"flags={args.flags:#x} seq={args.seq}")
    print(f"flash at boot offset {BOOTMETA_OFF:#x} (block 11, erase block aligned)")
    return 0


def cmd_test_version(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    old = bytes(data[VERSION_STRING_OFF : VERSION_STRING_OFF + VERSION_STRING_LEN])
    if old != VERSION_STOCK:
        die(f"unexpected version bytes at {VERSION_STRING_OFF:#x}: {old!r}")
    data[VERSION_STRING_OFF : VERSION_STRING_OFF + VERSION_STRING_LEN] = VERSION_STAGE2
    Path(args.out).write_bytes(data)
    print(f"test patch: {old.decode()} -> {VERSION_STAGE2.decode()} at {VERSION_STRING_OFF:#x}")
    print(f"wrote {args.out} (sha256 {sha256_hex(data)})")
    print()
    print("WARNING: this only changes the U-Boot banner string. Before writing it")
    print("to NAND, verify on serial that the BootROM accepts the modified image")
    print("(secure-boot / digest check). Keep a known-good boot dump for recovery.")
    return 0


def cmd_stage2(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    blob, symbols = load_stage2_assets(Path(args.blob), Path(args.map))
    apply_stage2(data, blob, symbols)
    Path(args.out).write_bytes(data)
    print(f"applied stage-2 zxboot patch: blob {len(blob)} bytes @ {CAVE_OFF:#x}")
    print(f"  hook slot_select @ {HOOK_SLOT_OFF:#x} -> {CAVE_OFF + symbols['hook_slot']:#x} "
          f"({data[HOOK_SLOT_OFF:HOOK_SLOT_OFF + 4].hex()})")
    print(f"  hook bootargs    @ {HOOK_BOOTARGS_OFF:#x} -> {CAVE_OFF + symbols['hook_bootargs']:#x} "
          f"({data[HOOK_BOOTARGS_OFF:HOOK_BOOTARGS_OFF + 4].hex()})")
    print(f"  version marker   : {VERSION_STOCK.decode()} -> {VERSION_STAGE2.decode()}")
    print(f"wrote {args.out}: {len(data)} bytes, sha256 {sha256_hex(data)}")
    for blk in (1, 3, 6):
        print(f"  changed NAND erase block {blk} @ {blk * BLOCK_SIZE:#x}")
    return 0


def cmd_verify_stage2(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    blob, symbols = load_stage2_assets(Path(args.blob), Path(args.map))
    ok = True
    if bytes(data[VERSION_STRING_OFF : VERSION_STRING_OFF + VERSION_STRING_LEN]) != VERSION_STAGE2:
        print("FAIL: version marker is not SGUV2.0.0B08")
        ok = False
    if bytes(data[CAVE_OFF : CAVE_OFF + len(blob)]) != blob:
        print("FAIL: cave blob differs from zxboot_stage2.bin")
        ok = False
    if not region_all_ff(data, CAVE_OFF + len(blob), CAVE_SIZE - len(blob)):
        print("FAIL: cave tail is not FF")
        ok = False
    expect_slot = encode_bl(HOOK_SLOT_OFF, CAVE_OFF + symbols["hook_slot"])
    expect_bargs = encode_bl(HOOK_BOOTARGS_OFF, CAVE_OFF + symbols["hook_bootargs"])
    if bytes(data[HOOK_SLOT_OFF : HOOK_SLOT_OFF + 4]) != expect_slot:
        print("FAIL: slot hook instruction mismatch")
        ok = False
    if bytes(data[HOOK_BOOTARGS_OFF : HOOK_BOOTARGS_OFF + 4]) != expect_bargs:
        print("FAIL: bootargs hook instruction mismatch")
        ok = False
    if ok:
        print(f"OK: {args.dump} matches stage-2 zxboot patch (sha256 {sha256_hex(data)})")
        return 0
    return 1


def cmd_build_blob(args: argparse.Namespace) -> int:
    extract_text(Path(args.obj), Path(args.out_bin), Path(args.out_map))
    return 0


def cmd_compose(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))

    if args.version_test:
        old = bytes(data[VERSION_STRING_OFF : VERSION_STRING_OFF + VERSION_STRING_LEN])
        if old != VERSION_STOCK:
            die("version-test requires stock SGUV2.0.0B07 dump")
        data[VERSION_STRING_OFF : VERSION_STRING_OFF + VERSION_STRING_LEN] = VERSION_STAGE2
        print(f"applied version test patch: {old.decode()} -> {VERSION_STAGE2.decode()}")

    if args.patch_code:
        blob = Path(args.patch_code).read_bytes()
        if len(blob) > PATCH_CODE_SIZE:
            die(f"patch-code blob too large ({len(blob)} > {PATCH_CODE_SIZE})")
        if not all(b == 0xFF for b in data[PATCH_CODE_OFF : PATCH_CODE_OFF + PATCH_CODE_SIZE]):
            die(f"patch-code region {PATCH_CODE_OFF:#x} is not free in dump")
        data[PATCH_CODE_OFF : PATCH_CODE_OFF + len(blob)] = blob
        print(f"installed legacy patch-code blob ({len(blob)} bytes) at {PATCH_CODE_OFF:#x} (unused by stage 2)")

    if args.bootmeta:
        meta = Path(args.bootmeta).read_bytes()
        if len(meta) != BOOTMETA_SIZE:
            die(f"bootmeta block must be {BOOTMETA_SIZE} bytes, got {len(meta)}")
        check = parse_bootmeta(meta)
        if not check["crc_ok"]:
            die("bootmeta block failed magic/CRC validation")
        if not region_all_ff(data, BOOTMETA_OFF, BOOTMETA_SIZE):
            die(f"bootmeta region {BOOTMETA_OFF:#x} is not free in dump")
        data[BOOTMETA_OFF : BOOTMETA_OFF + BOOTMETA_SIZE] = meta
        print(f"embedded bootmeta block at {BOOTMETA_OFF:#x} (tries={check['tries']}/{check['max_tries']}, flags={check['flags']:#x})")

    Path(args.out).write_bytes(data)
    print(f"wrote {args.out}: {len(data)} bytes, sha256 {sha256_hex(data)}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="SG350H zxboot patch / bootmeta helper (offline only)")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("info", help="show layout and hook points of a boot dump")
    s.add_argument("dump")
    s.set_defaults(func=cmd_info)

    s = sub.add_parser("make-bootmeta", help="generate a bootmeta image (default 128 KiB block)")
    s.add_argument("--out", required=True)
    s.add_argument("--tries", type=int, default=0)
    s.add_argument("--max-tries", type=int, default=3)
    s.add_argument("--flags", type=lambda x: int(x, 0), default=0)
    s.add_argument("--seq", type=int, default=0)
    s.add_argument("--size", type=lambda x: int(x, 0), default=BOOTMETA_SIZE,
                   help="output size in bytes (use 0x800 for the NAND page image)")
    s.set_defaults(func=cmd_make_bootmeta)

    s = sub.add_parser("parse-bootmeta", help="decode and verify a bootmeta block")
    s.add_argument("file")
    s.set_defaults(func=cmd_parse_bootmeta)

    s = sub.add_parser("test-version", help="make a 1-byte banner test image")
    s.add_argument("dump")
    s.add_argument("out")
    s.set_defaults(func=cmd_test_version)

    s = sub.add_parser("build-blob", help="extract/resolve flat code blob from stage2 ELF object")
    s.add_argument("obj")
    s.add_argument("out_bin")
    s.add_argument("out_map")
    s.set_defaults(func=cmd_build_blob)

    s = sub.add_parser("stage2", help="apply stage-2 cave hooks to a stock 2 MiB boot dump")
    s.add_argument("dump")
    s.add_argument("out")
    s.add_argument("--blob", default=str(DEFAULT_BLOB))
    s.add_argument("--map", default=str(DEFAULT_MAP))
    s.set_defaults(func=cmd_stage2)

    s = sub.add_parser("verify-stage2", help="verify a stage-2 patched boot image")
    s.add_argument("dump")
    s.add_argument("--blob", default=str(DEFAULT_BLOB))
    s.add_argument("--map", default=str(DEFAULT_MAP))
    s.set_defaults(func=cmd_verify_stage2)

    s = sub.add_parser("compose", help="compose a 2 MiB boot image with optional blobs")
    s.add_argument("dump")
    s.add_argument("--out", required=True)
    s.add_argument("--version-test", action="store_true")
    s.add_argument("--patch-code", help="legacy raw code blob for block 7 (unused by stage 2)")
    s.add_argument("--bootmeta", help="128 KiB bootmeta block for block 11")
    s.set_defaults(func=cmd_compose)
    return p


def main() -> int:
    args = build_parser().parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
