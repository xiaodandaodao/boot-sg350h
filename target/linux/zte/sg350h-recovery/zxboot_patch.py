#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""ZTE ZX279133 zxboot patch / bootmeta helper (offline only).

Supports two boards sharing the same 2 MiB `boot` MTD dump format:

  sg350h   STAR SG350H (U-Boot 2021.01, SGUV2.0.0B07 -> patched B08)
  sk-d840n Skyworth SK-D840N (U-Boot 2021.01-svn308776 -> patched rec308776)

Both stock images keep the ZTE BootROM header plus first-stage BTL at 0x0,
U-Boot proper at file 0x20000, an FF code cave at 0x20200..0x20800, a
version/banner string, and a U-Boot environment block at 0x180000. The two
boards differ in link address, hook offsets, external helper VAs, banner
offset and bootmeta block; those differences live in BOARDS below.

SG350H layout:
    0x020000 - 0x0d1630   U-Boot proper (VA = file + 0x88000000)
    0x0201f8 - 0x020800   FF cave (stage-2 code lives at 0x20200..0x20800)
    0x0d1600 - 0x0d160c   version string SGUV2.0.0B07 -> B08
    0x160000 - 0x180000   block 11: bootmeta (128 KiB erase block)
    0x180000 - 0x1a0000   block 12: U-Boot env (never patch)
    0x1a0000 - 0x200000   blocks 13-15: reserve

SK-D840N layout:
    0x020000 - 0x0c8000   U-Boot proper (VA = file + 0x87fe0000)
    0x0201f8 - 0x020800   FF cave (stage-2 code lives at 0x20200..0x20800)
    0x092927 - 0x092930   version string svn308776 -> rec308776
    0x0c8000 - 0x180000   FF padding (blocks 6-11)
    0x180000 - 0x1a0000   block 12: U-Boot env (never patch; env contents may
                          differ between stock units / community images)
    0x1a0000 - 0x1c0000   block 13: bootmeta
    0x1c0000 - 0x200000   blocks 14-15: FF reserve

Stage 2 patches only the erase blocks containing the cave, hooks and version
marker. This tool only manipulates offline files; it never flashes anything.
"""

import argparse
import binascii
import hashlib
import json
import struct
import sys
from pathlib import Path

BOOT_SIZE = 0x200000
BLOCK_SIZE = 0x20000
BOOTROM_HEADER_MAGIC = b"0001ZXIC"

BOOTMETA_MAGIC = b"SGRC"
BOOTMETA_VERSION = 1
BOOTMETA_FORMAT = "<4sHHIII8sI"  # magic, ver, max_tries, tries, flags, seq, rsvd, crc32
BOOTMETA_STRUCT_SIZE = struct.calcsize(BOOTMETA_FORMAT)
BOOTMETA_FLAG_FORCE_RECOVERY = 1 << 0
BOOTMETA_FLAG_RECOVERY_REQUEST = 1 << 1
BOOTMETA_BLOCK_SIZE = 0x20000  # one 128 KiB NAND erase block

SELF_DIR = Path(__file__).resolve().parent

BOARDS = {
    "sg350h": {
        "title": "STAR SG350H (U-Boot 2021.01, SGUV2.0.0B07)",
        "short": "SG350H",
        "match_mode": "full",
        "stock_full_sha256": "11076f1d21a6fb259df8e153a1e97e9de07967bfdc64c16945f637413df97a2f",
        "stage1_range": (0x00000, 0x20000),
        "stage1_sha256": "2ddcc300c1116a019e66a3cff88c836002dd6c26ed37f11cd2b26607c3656b39",
        "stage2_range": (0x20000, 0x180000),
        "stage2_sha256": "a60159931b8b974d5147e3f28ca818eaf453b7250e149ba4251cc0d01e5e3303",
        # SG350H U-Boot proper is linked with file offset + 0x88000000.
        "va_delta": 0x88000000,
        "uboot_end": 0x0D1630,
        "free_tail_start": 0x0D1630,
        "free_tail_end": 0x0E0000,
        "cave_off": 0x020200,
        "cave_size": 0x000600,
        "version_off": 0x0D1600,
        "version_len": 12,
        "version_stock": b"SGUV2.0.0B07",
        "version_patched": b"SGUV2.0.0B08",
        "hooks": [
            {"name": "slot_select", "off": 0x0620DC,
             "stock": bytes.fromhex("b64b40f9"), "symbol": "hook_slot"},
            {"name": "bootargs", "off": 0x0624B4,
             "stock": bytes.fromhex("a1030491"), "symbol": "hook_bootargs"},
        ],
        "bootmeta_off": 0x160000,
        "bootmeta_block": 11,
        "bootmeta_size": BOOTMETA_BLOCK_SIZE,
        "env_off": 0x180000,
        "env_size": 0x20000,
        "changed_blocks": (1, 3, 6),
        "blob": "zxboot_stage2.bin",
        "map": "zxboot_stage2.json",
    },
    "sk-d840n": {
        "title": "Skyworth SK-D840N (U-Boot 2021.01-svn308776)",
        "short": "SK-D840N",
        # Public svn308776 image from huxiangjs/SK-D840N-OpenWRT has a
        # community env/layout, while stock ZWRT units may carry a different
        # env block with identical stage1/stage2. Match on stage1+stage2 and
        # leave the env block (0x180000..0x1a0000) untouched.
        "match_mode": "regions",
        "stock_full_sha256": "0f8efd0c8cb1083e813bcf6a3c6a138670fad5f3d6ec79330b410c15afe1f941",
        "stage1_range": (0x00000, 0x20000),
        "stage1_sha256": "d4d7a4bf90fc26cc61c76000bb272fac3113c14525ab7119c3d10fbd477231f4",
        "stage2_range": (0x20000, 0x180000),
        "stage2_sha256": "5b084490813b540c1a82ddf2e2d4de46080e6cfe47b15b2e6575bdf3fe198fe9",
        # SK-D840N U-Boot proper is linked with file offset + 0x87fe0000,
        # i.e. stage2 file 0x20000 -> VA 0x88000000, cave -> 0x88000200.
        "va_delta": 0x87FE0000,
        "uboot_end": 0x0C8000,
        "free_tail_start": 0x0C8000,
        "free_tail_end": 0x180000,
        "cave_off": 0x020200,
        "cave_size": 0x000600,
        "version_off": 0x092927,
        "version_len": 9,
        "version_stock": b"svn308776",
        "version_patched": b"rec308776",
        "hooks": [
            {"name": "slot_select", "off": 0x062D90,
             "stock": bytes.fromhex("b55740f9"), "symbol": "hook_slot"},
            {"name": "stash_slot", "off": 0x063140,
             "stock": bytes.fromhex("f30300aa"), "symbol": "hook_stash"},
            {"name": "bootargs", "off": 0x0631D0,
             "stock": bytes.fromhex("a1630491"), "symbol": "hook_bootargs"},
        ],
        "bootmeta_off": 0x1A0000,
        "bootmeta_block": 13,
        "bootmeta_size": BOOTMETA_BLOCK_SIZE,
        "env_off": 0x180000,
        "env_size": 0x20000,
        "tail_free_check": (0x1A0000, 0x60000),
        "changed_blocks": (1, 3, 4),
        "blob": "zxboot_stage2_sk-d840n.bin",
        "map": "zxboot_stage2_sk-d840n.json",
    },
}


def die(msg: str) -> None:
    print(f"error: {msg}", file=sys.stderr)
    raise SystemExit(2)


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def load_boot(path: Path) -> bytearray:
    data = bytearray(path.read_bytes())
    if len(data) != BOOT_SIZE:
        die(f"{path}: expected {BOOT_SIZE} bytes (2 MiB boot mtd), got {len(data)}")
    if BOOTROM_HEADER_MAGIC not in data[:0x200]:
        print("warning: ZXIC BootROM magic not found in first 512 bytes", file=sys.stderr)
    return data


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
    size: int = BOOTMETA_BLOCK_SIZE,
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
    body = buf[: BOOTMETA_STRUCT_SIZE - 4]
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


def board_is_stock(p: dict, data: bytes) -> bool:
    if p["match_mode"] == "full":
        return sha256_hex(data) == p["stock_full_sha256"]
    s1a, s1b = p["stage1_range"]
    s2a, s2b = p["stage2_range"]
    return (
        sha256_hex(data[s1a:s1b]) == p["stage1_sha256"]
        and sha256_hex(data[s2a:s2b]) == p["stage2_sha256"]
    )


def board_has_patched_marker(p: dict, data: bytes) -> bool:
    return bytes(
        data[p["version_off"] : p["version_off"] + p["version_len"]]
    ) == p["version_patched"]


def detect_board(data: bytes, preferred: str | None = None) -> str:
    if preferred:
        if preferred not in BOARDS:
            die(f"unknown board {preferred!r}")
        return preferred
    for bid, p in BOARDS.items():
        if board_is_stock(p, data) or board_has_patched_marker(p, data):
            return bid
    if BOOTROM_HEADER_MAGIC in data[:0x200]:
        for bid, p in BOARDS.items():
            if bytes(
                data[p["version_off"] : p["version_off"] + p["version_len"]]
            ) == p["version_stock"]:
                return bid
    die("cannot identify board from image; pass --board sg350h|sk-d840n")
    raise AssertionError


def board_assets(
    p: dict, blob_arg: str | None, map_arg: str | None
) -> tuple[bytes, dict[str, int], Path, Path]:
    blob_path = Path(blob_arg) if blob_arg else SELF_DIR / p["blob"]
    map_path = Path(map_arg) if map_arg else SELF_DIR / p["map"]
    blob, symbols = load_stage2_assets(p, blob_path, map_path)
    return blob, symbols, blob_path, map_path


# ---------------------------------------------------------------------------
# ELF64 flat-binary extraction for stage2 assembly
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


def extract_text(obj_path: Path, out_bin: Path, out_map: Path, board_id: str) -> None:
    p = BOARDS[board_id]
    cave_size = p["cave_size"]
    cave_va = p["cave_off"] + p["va_delta"]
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

    required = [h["symbol"] for h in p["hooks"]]
    for sym in required:
        if sym not in syms:
            die(f"missing symbol {sym} in object for {board_id}")
        if syms[sym] % 4:
            die(f"symbol {sym} not 4-byte aligned")
        if not (0 <= syms[sym] < len(blob)):
            die(f"symbol {sym} outside .text")

    if len(blob) > cave_size:
        die(f"stage-2 blob too large ({len(blob)} > {cave_size})")

    out_bin.write_bytes(blob)
    out_map.write_text(json.dumps(syms, indent=2, sort_keys=True) + "\n")
    print(f"board      : {board_id} ({p['title']})")
    print(f"text size  : {len(blob)} bytes ({len(blob):#x}), cave budget {cave_size:#x}")
    for h in p["hooks"]:
        sym = h["symbol"]
        print(f"{sym:<11}: +{syms[sym]:#x} -> VA {cave_va + syms[sym]:#010x}")
    print(f"wrote {out_bin} and {out_map}")


def load_stage2_assets(
    p: dict, blob_path: Path, map_path: Path
) -> tuple[bytes, dict[str, int]]:
    if not blob_path.is_file():
        die(f"stage-2 blob not found: {blob_path}")
    if not map_path.is_file():
        die(f"stage-2 symbol map not found: {map_path}")
    blob = blob_path.read_bytes()
    if not blob or len(blob) > p["cave_size"]:
        die(f"invalid stage-2 blob size: {len(blob)} bytes (cave {p['cave_size']:#x})")
    try:
        symbols = json.loads(map_path.read_text())
    except json.JSONDecodeError as exc:
        die(f"invalid symbol map JSON: {exc}")
    for h in p["hooks"]:
        if h["symbol"] not in symbols:
            die(f"symbol map missing {h['symbol']}")
    return blob, symbols


def validate_stock_for_patch(p: dict, data: bytes) -> None:
    if not board_is_stock(p, data):
        if p["match_mode"] == "full":
            die(
                f"input boot dump differs from the known {p['short']} stock image "
                f"(sha256 {p['stock_full_sha256']}); refusing to guess patch offsets"
            )
        die(
            f"input boot dump differs from the known {p['short']} stock stage1/stage2 "
            f"(stage1 {p['stage1_sha256']}, stage2 {p['stage2_sha256']}); "
            "refusing to guess patch offsets"
        )
    if BOOTROM_HEADER_MAGIC not in data[:0x200]:
        die("ZXIC BootROM magic not found in first 512 bytes")
    cave_off, cave_size = p["cave_off"], p["cave_size"]
    if not region_all_ff(data, cave_off, cave_size):
        die(f"cave {cave_off:#x}..{cave_off + cave_size:#x} is not empty FF")
    if bytes(
        data[p["version_off"] : p["version_off"] + p["version_len"]]
    ) != p["version_stock"]:
        die(f"unexpected stock version string at {p['version_off']:#x}")
    for h in p["hooks"]:
        off = h["off"]
        if bytes(data[off : off + 4]) != h["stock"]:
            die(f"hook point {off:#x} ({h['name']}) does not match stock instruction")
    if "tail_free_check" in p:
        toff, tlen = p["tail_free_check"]
        if not region_all_ff(data, toff, tlen):
            die(
                f"reserved tail {toff:#x}..{toff + tlen:#x} is not all FF; "
                "refusing to share the bootmeta block"
            )


def apply_stage2(
    p: dict, data: bytearray, blob: bytes, symbols: dict[str, int]
) -> None:
    validate_stock_for_patch(p, data)

    cave_off, cave_size = p["cave_off"], p["cave_size"]
    data[cave_off : cave_off + len(blob)] = blob
    data[cave_off + len(blob) : cave_off + cave_size] = b"\xFF" * (cave_size - len(blob))

    for h in p["hooks"]:
        off = h["off"]
        target = cave_off + symbols[h["symbol"]]
        data[off : off + 4] = encode_bl(off, target)

    data[p["version_off"] : p["version_off"] + p["version_len"]] = p["version_patched"]


def changed_blocks_for(p: dict, blob_len: int) -> list[int]:
    ranges = [
        (p["cave_off"], p["cave_off"] + blob_len),
        (p["version_off"], p["version_off"] + p["version_len"]),
    ]
    for h in p["hooks"]:
        ranges.append((h["off"], h["off"] + 4))
    blocks = set()
    for a, b in ranges:
        blocks.update(range(a // BLOCK_SIZE, (b - 1) // BLOCK_SIZE + 1))
    return sorted(blocks)


def cmd_info(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    board_id = detect_board(data, args.board)
    p = BOARDS[board_id]
    stock = board_is_stock(p, data)
    ver = bytes(data[p["version_off"] : p["version_off"] + p["version_len"]])
    print(f"image            : {args.dump}")
    print(f"board            : {board_id} ({p['title']})")
    print(f"size             : {len(data)} bytes ({len(data) // BLOCK_SIZE} x 128 KiB blocks)")
    print(f"sha256           : {sha256_hex(data)}")
    if p["match_mode"] == "full":
        print(f"stock sha256     : {p['stock_full_sha256']} ({'MATCH' if stock else 'differs'})")
    else:
        s1a, s1b = p["stage1_range"]
        s2a, s2b = p["stage2_range"]
        m1 = sha256_hex(data[s1a:s1b]) == p["stage1_sha256"]
        m2 = sha256_hex(data[s2a:s2b]) == p["stage2_sha256"]
        print(f"stock stage1 sha : {p['stage1_sha256']} ({'MATCH' if m1 else 'differs'})")
        print(f"stock stage2 sha : {p['stage2_sha256']} ({'MATCH' if m2 else 'differs'})")
        print(f"env block sha256 : {sha256_hex(bytes(data[p['env_off']:p['env_off'] + p['env_size']]))}")
    print(f"bootrom magic    : {'yes' if BOOTROM_HEADER_MAGIC in data[:0x200] else 'no'}")
    ver_state = (
        "stock" if ver == p["version_stock"]
        else "patched" if ver == p["version_patched"]
        else "unexpected"
    )
    print(f"version string   : {ver.decode('ascii', 'replace')} @ {p['version_off']:#x} ({ver_state})")
    cave_va = p["cave_off"] + p["va_delta"]
    print(f"u-boot link base : file+{p['va_delta']:#x} "
          f"(stage2 VA {p['stage2_range'][0] + p['va_delta']:#010x})")
    print(f"u-boot proper    : {p['stage2_range'][0]:#x}..{p['uboot_end']:#x} (last non-FF)")
    print(f"stage-2 cave     : {p['cave_off']:#x}..{p['cave_off'] + p['cave_size']:#x} "
          f"({'FF (free)' if region_all_ff(data, p['cave_off'], p['cave_size']) else 'modified/occupied'}) "
          f"VA {cave_va:#010x}")
    print()
    print("layout:")
    if board_id == "sg350h":
        rows = [
            ("bootrom+btl", 0, 0x9C80, "ZXIC first-stage bootloader"),
            ("u-boot proper", 0x20000, p["uboot_end"] - 0x20000, "stock U-Boot 2021.01; cave @ 0x20200"),
            ("free tail", p["free_tail_start"], p["free_tail_end"] - p["free_tail_start"], "same erase block as U-Boot tail"),
            ("legacy-patch", 0x0E0000, 0x20000, "block 7: unused by stage 2 (not executable)"),
            ("free", 0x100000, 0x60000, "blocks 9-10"),
            ("bootmeta", p["bootmeta_off"], p["bootmeta_size"], "block 11: boot counter / recovery flags"),
            ("env", p["env_off"], p["env_size"], "block 12: U-Boot env (never patch by hand)"),
            ("zero-reserve", 0x1A0000, BOOT_SIZE - 0x1A0000, "blocks 13-15"),
        ]
    else:
        rows = [
            ("bootrom+btl", 0, 0x20000, "ZXIC first-stage bootloader"),
            ("u-boot proper", 0x20000, p["uboot_end"] - 0x20000, "stock U-Boot 2021.01-svn308776; cave @ 0x20200"),
            ("free tail", p["free_tail_start"], p["free_tail_end"] - p["free_tail_start"], "FF padding: blocks 5-11"),
            ("env", p["env_off"], p["env_size"], "block 12: U-Boot env (never patch by hand)"),
            ("bootmeta", p["bootmeta_off"], p["bootmeta_size"], "block 13: boot counter / recovery flags"),
            ("ff-reserve", 0x1C0000, BOOT_SIZE - 0x1C0000, "blocks 14-15: FF reserve"),
        ]
    for name, off, size, note in rows:
        if name in ("bootrom+btl", "u-boot proper"):
            state = "stock" if stock else "patched/custom"
        elif name == "env":
            state = f"{region_nonzero_count(data, off, size)} non-zero bytes"
        elif name == "zero-reserve":
            state = "zero (free)" if region_nonzero_count(data, off, size) == 0 else "NOT free"
        elif name in ("legacy-patch", "ff-reserve"):
            state = "FF (free)" if region_all_ff(data, off, size) else "in use"
        else:
            state = "FF (free)" if region_all_ff(data, off, size) else "in use"
        print(f"  {off:#08x}-{off + size:#08x}  {name:<15} {state:<22} {note}")
    print()
    print(f"stage-2 hooks (file offsets; VA = file + {p['va_delta']:#x}):")
    for h in p["hooks"]:
        print(f"  {h['name']:<13} @ {h['off']:#08x} / VA {h['off'] + p['va_delta']:#010x} "
              f"stock {h['stock'].hex()} -> now {bytes(data[h['off']:h['off']+4]).hex()}")
    print(f"  injected code @ {p['cave_off']:#08x}..{p['cave_off'] + p['cave_size']:#08x} / VA "
          f"{cave_va:#010x}..{cave_va + p['cave_size']:#010x}")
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
    if args.board not in BOARDS:
        die(f"unknown board {args.board!r}")
    p = BOARDS[args.board]
    block = pack_bootmeta(args.tries, args.max_tries, args.flags, args.seq, args.size)
    Path(args.out).write_bytes(block)
    print(f"wrote {args.out}: {len(block)} bytes, tries={args.tries}/{args.max_tries} "
          f"flags={args.flags:#x} seq={args.seq}")
    print(f"for {args.board}: flash at boot offset {p['bootmeta_off']:#x} "
          f"(block {p['bootmeta_block']}, erase block aligned)")
    return 0


def cmd_test_version(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    board_id = detect_board(data, args.board)
    p = BOARDS[board_id]
    if not board_is_stock(p, data):
        die(f"input dump is not a stock {p['short']} image")
    old = bytes(data[p["version_off"] : p["version_off"] + p["version_len"]])
    if old != p["version_stock"]:
        die(f"unexpected version bytes at {p['version_off']:#x}: {old!r}")
    data[p["version_off"] : p["version_off"] + p["version_len"]] = p["version_patched"]
    Path(args.out).write_bytes(data)
    print(f"board: {board_id}")
    print(f"test patch: {old.decode()} -> {p['version_patched'].decode()} at {p['version_off']:#x}")
    print(f"wrote {args.out} (sha256 {sha256_hex(data)})")
    print()
    print("WARNING: this only changes the U-Boot banner string. Before writing it")
    print("to NAND, verify on serial that the BootROM accepts the modified image")
    print("(secure-boot / digest check). Keep a known-good boot dump for recovery.")
    return 0


def cmd_stage2(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    board_id = detect_board(data, args.board)
    p = BOARDS[board_id]
    blob, symbols, _, _ = board_assets(p, args.blob, args.map)
    apply_stage2(p, data, blob, symbols)
    Path(args.out).write_bytes(data)
    print(f"board: {board_id} ({p['title']})")
    print(f"applied stage-2 zxboot patch: blob {len(blob)} bytes @ {p['cave_off']:#x}")
    for h in p["hooks"]:
        off = h["off"]
        print(f"  hook {h['name']:<13} @ {off:#x} -> {p['cave_off'] + symbols[h['symbol']]:#x} "
              f"({bytes(data[off:off + 4]).hex()})")
    print(f"  version marker   : {p['version_stock'].decode()} -> {p['version_patched'].decode()}")
    print(f"wrote {args.out}: {len(data)} bytes, sha256 {sha256_hex(data)}")
    for blk in changed_blocks_for(p, len(blob)):
        print(f"  changed NAND erase block {blk} @ {blk * BLOCK_SIZE:#x}")
    return 0


def cmd_verify_stage2(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    board_id = detect_board(data, args.board)
    p = BOARDS[board_id]
    blob, symbols, _, _ = board_assets(p, args.blob, args.map)
    ok = True
    if not board_has_patched_marker(p, data):
        print(f"FAIL: version marker is not {p['version_patched'].decode()}")
        ok = False
    if bytes(data[p["cave_off"] : p["cave_off"] + len(blob)]) != blob:
        print(f"FAIL: cave blob differs from {p['blob']}")
        ok = False
    if not region_all_ff(data, p["cave_off"] + len(blob), p["cave_size"] - len(blob)):
        print("FAIL: cave tail is not FF")
        ok = False
    s1a, s1b = p["stage1_range"]
    if sha256_hex(data[s1a:s1b]) != p["stage1_sha256"]:
        print("FAIL: stage1 differs from stock hash")
        ok = False
    for h in p["hooks"]:
        expect = encode_bl(h["off"], p["cave_off"] + symbols[h["symbol"]])
        if bytes(data[h["off"] : h["off"] + 4]) != expect:
            print(f"FAIL: {h['name']} hook instruction mismatch")
            ok = False
    if ok:
        print(f"OK: {args.dump} matches {board_id} stage-2 zxboot patch (sha256 {sha256_hex(data)})")
        return 0
    return 1


def cmd_build_blob(args: argparse.Namespace) -> int:
    if args.board not in BOARDS:
        die(f"unknown board {args.board!r}")
    extract_text(Path(args.obj), Path(args.out_bin), Path(args.out_map), args.board)
    return 0


def cmd_compose(args: argparse.Namespace) -> int:
    data = load_boot(Path(args.dump))
    board_id = detect_board(data, args.board)
    p = BOARDS[board_id]

    if args.version_test:
        old = bytes(data[p["version_off"] : p["version_off"] + p["version_len"]])
        if old != p["version_stock"]:
            die(f"version-test requires stock {p['version_stock'].decode()} dump")
        data[p["version_off"] : p["version_off"] + p["version_len"]] = p["version_patched"]
        print(f"applied version test patch ({board_id}): {old.decode()} -> {p['version_patched'].decode()}")

    if args.patch_code:
        if board_id != "sg350h":
            die("--patch-code is only supported for sg350h")
        blob = Path(args.patch_code).read_bytes()
        if len(blob) > 0x20000:
            die(f"patch-code blob too large ({len(blob)} > 0x20000)")
        if not region_all_ff(data, 0x0E0000, 0x20000):
            die("patch-code region 0xe0000 is not free in dump")
        data[0x0E0000 : 0x0E0000 + len(blob)] = blob
        print(f"installed legacy patch-code blob ({len(blob)} bytes) at 0xe0000 (unused by stage 2)")

    if args.bootmeta:
        meta = Path(args.bootmeta).read_bytes()
        if len(meta) != p["bootmeta_size"]:
            die(f"bootmeta block must be {p['bootmeta_size']} bytes, got {len(meta)}")
        check = parse_bootmeta(meta)
        if not check["crc_ok"]:
            die("bootmeta block failed magic/CRC validation")
        if not region_all_ff(data, p["bootmeta_off"], p["bootmeta_size"]):
            die(f"bootmeta region {p['bootmeta_off']:#x} is not free in dump")
        data[p["bootmeta_off"] : p["bootmeta_off"] + p["bootmeta_size"]] = meta
        print(f"embedded bootmeta block at {p['bootmeta_off']:#x} "
              f"(tries={check['tries']}/{check['max_tries']}, flags={check['flags']:#x})")

    Path(args.out).write_bytes(data)
    print(f"wrote {args.out}: {len(data)} bytes, sha256 {sha256_hex(data)}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="ZX279133 zxboot patch / bootmeta helper (offline only)")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("info", help="show layout and hook points of a boot dump")
    s.add_argument("dump")
    s.add_argument("--board", choices=sorted(BOARDS), help="force board profile")
    s.set_defaults(func=cmd_info)

    s = sub.add_parser("make-bootmeta", help="generate a bootmeta image (default 128 KiB block)")
    s.add_argument("--board", default="sg350h", choices=sorted(BOARDS),
                   help="target board (only affects printed flash offset)")
    s.add_argument("--out", required=True)
    s.add_argument("--tries", type=int, default=0)
    s.add_argument("--max-tries", type=int, default=3)
    s.add_argument("--flags", type=lambda x: int(x, 0), default=0)
    s.add_argument("--seq", type=int, default=0)
    s.add_argument("--size", type=lambda x: int(x, 0), default=BOOTMETA_BLOCK_SIZE,
                   help="output size in bytes (use 0x800 for the NAND page image)")
    s.set_defaults(func=cmd_make_bootmeta)

    s = sub.add_parser("parse-bootmeta", help="decode and verify a bootmeta block")
    s.add_argument("file")
    s.set_defaults(func=cmd_parse_bootmeta)

    s = sub.add_parser("test-version", help="make a version-marker test image")
    s.add_argument("dump")
    s.add_argument("out")
    s.add_argument("--board", choices=sorted(BOARDS), help="force board profile")
    s.set_defaults(func=cmd_test_version)

    s = sub.add_parser("build-blob", help="extract/resolve flat code blob from stage2 ELF object")
    s.add_argument("--board", default="sg350h", choices=sorted(BOARDS))
    s.add_argument("obj")
    s.add_argument("out_bin")
    s.add_argument("out_map")
    s.set_defaults(func=cmd_build_blob)

    s = sub.add_parser("stage2", help="apply stage-2 cave hooks to a stock 2 MiB boot dump")
    s.add_argument("dump")
    s.add_argument("out")
    s.add_argument("--board", choices=sorted(BOARDS), help="force board profile")
    s.add_argument("--blob", help="override stage-2 blob (default depends on board)")
    s.add_argument("--map", help="override stage-2 symbol map (default depends on board)")
    s.set_defaults(func=cmd_stage2)

    s = sub.add_parser("verify-stage2", help="verify a stage-2 patched boot image")
    s.add_argument("dump")
    s.add_argument("--board", choices=sorted(BOARDS), help="force board profile")
    s.add_argument("--blob", help="override stage-2 blob (default depends on board)")
    s.add_argument("--map", help="override stage-2 symbol map (default depends on board)")
    s.set_defaults(func=cmd_verify_stage2)

    s = sub.add_parser("compose", help="compose a 2 MiB boot image with optional blobs")
    s.add_argument("dump")
    s.add_argument("--out", required=True)
    s.add_argument("--board", choices=sorted(BOARDS), help="force board profile")
    s.add_argument("--version-test", action="store_true")
    s.add_argument("--patch-code", help="legacy raw code blob for block 7 (SG350H only, unused)")
    s.add_argument("--bootmeta", help="128 KiB bootmeta block for the board bootmeta block")
    s.set_defaults(func=cmd_compose)
    return p


def main() -> int:
    args = build_parser().parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())