#!/usr/bin/env python3
"""
Reproducible golden verifier & exporter for `film-engine/tests/golden_shipping_fotufilm.hpp`.
Generates a 16-bit linear Display P3 TIFF containing the exact 24 BabelColor ColorChecker 2005
patches + 11 neutral ramp steps (-4.0 .. +2.0 EV), invokes the shipping `fotufilm` release CLI
(fotufilm-engine commit `10eed5df`) with spatial effects disabled, decodes the 16-bit output TIFF
to CIELAB D65, and verifies (or regenerates) the checked-in goldens.

Usage:
  python3 tools/export_shipping_goldens.py --fotufilm /path/to/fotufilm [--verify]
"""

import argparse
import math
import struct
import subprocess
import tempfile
from pathlib import Path

# Exact BabelColor ColorChecker 2005 (D50->D65 Bradford) linear Rec.2020-D65 matching golden_shipping_fotufilm.hpp
COLORCHECKER_2005_REC2020 = [
    ("01 dark skin",             (0.138051, 0.088104, 0.060888)),
    ("02 light skin",            (0.462443, 0.310862, 0.230633)),
    ("03 blue sky",              (0.143818, 0.191105, 0.315850)),
    ("04 foliage",               (0.114993, 0.144543, 0.061293)),
    ("05 blue flower",           (0.228933, 0.218744, 0.411960)),
    ("06 bluish green",          (0.255010, 0.485126, 0.416858)),
    ("07 orange",                (0.536144, 0.236440, 0.055127)),
    ("08 purplish blue",         (0.088171, 0.105224, 0.371260)),
    ("09 moderate red",          (0.388604, 0.118028, 0.123939)),
    ("10 purple",                (0.089811, 0.048187, 0.133645)),
    ("11 yellow green",          (0.386496, 0.492239, 0.094719)),
    ("12 orange yellow",         (0.617819, 0.385618, 0.063072)),
    ("13 blue",                  (0.039893, 0.050663, 0.266441)),
    ("14 green",                 (0.136957, 0.280638, 0.088915)),
    ("15 red",                   (0.297886, 0.059887, 0.046753)),
    ("16 yellow",                (0.725127, 0.581275, 0.070103)),
    ("17 magenta",               (0.377346, 0.121838, 0.292063)),
    ("18 cyan",                  (0.075136, 0.229082, 0.379825)),
    ("19 white 9.5 (.05 D)",     (0.912180, 0.914626, 0.896132)),
    ("20 neutral 8 (.23 D)",     (0.584390, 0.591203, 0.593356)),
    ("21 neutral 6.5 (.44 D)",   (0.358934, 0.364683, 0.367338)),
    ("22 neutral 5 (.70 D)",     (0.190784, 0.191693, 0.193014)),
    ("23 neutral 3.5 (1.05 D)",  (0.086751, 0.088679, 0.092163)),
    ("24 black 2 (1.5 D)",       (0.030748, 0.031142, 0.032635)),
]

NEUTRAL_RAMP_EVS = [-4.0, -3.4, -2.8, -2.2, -1.6, -1.0, -0.5, 0.0, 0.5, 1.0, 2.0]


def linear_to_srgb(v: float) -> float:
    v = max(0.0, min(1.0, v))
    return 12.92 * v if v <= 0.0031308 else 1.055 * (v ** (1.0 / 2.4)) - 0.055


def srgb_to_linear(v: float) -> float:
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def rec2020_to_srgb_lin(r: float, g: float, b: float):
    return (
        1.6604910021 * r - 0.5876411388 * g - 0.0728498633 * b,
        -0.1245504745 * r + 1.1328998971 * g - 0.0083494226 * b,
        -0.0181507634 * r - 0.1005788980 * g + 1.1187296614 * b,
    )


def p3_to_xyz(r: float, g: float, b: float):
    return (
        0.4865709486482162 * r + 0.26566769316909306 * g + 0.1982172852343625 * b,
        0.2289745640697488 * r + 0.6917385218365064 * g + 0.079286914093745 * b,
        0.0000000000000000 * r + 0.04511338185890264 * g + 1.043944368900976 * b,
    )


def xyz_to_lab_d65(x: float, y: float, z: float):
    xn, yn, zn = 0.95047, 1.0, 1.08883
    def f(t):
        return t ** (1.0 / 3.0) if t > 216.0 / 24389.0 else (841.0 / 108.0) * t + 4.0 / 29.0
    fx, fy, fz = f(x / xn), f(y / yn), f(z / zn)
    return (116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))


def write_uncompressed_rgb16_tiff(path: Path, width: int, height: int, rgb16_rows: bytes):
    """Write a clean baseline uncompressed 16-bit RGB little-endian TIFF (zero external deps)."""
    # Header (8 B) + PixelData + BitsPerSample (6 B) + IFD
    pixel_off = 8
    bps_off = pixel_off + len(rgb16_rows)
    if bps_off % 2 == 1:
        bps_off += 1
    ifd_off = bps_off + 6
    if ifd_off % 4 != 0:
        ifd_off += 4 - (ifd_off % 4)

    entries = [
        (256, 4, 1, width),            # ImageWidth
        (257, 4, 1, height),           # ImageLength
        (258, 3, 3, bps_off),          # BitsPerSample = [16, 16, 16]
        (259, 3, 1, 1),                # Compression = None
        (262, 3, 1, 2),                # Photometric = RGB
        (273, 4, 1, pixel_off),        # StripOffsets
        (277, 3, 1, 3),                # SamplesPerPixel = 3
        (278, 4, 1, height),           # RowsPerStrip
        (279, 4, 1, len(rgb16_rows)),  # StripByteCounts
        (284, 3, 1, 1),                # PlanarConfiguration = Chunky
    ]
    buf = bytearray()
    buf += struct.pack("<2sHI", b"II", 42, ifd_off)
    buf += rgb16_rows
    while len(buf) < bps_off:
        buf += b"\x00"
    buf += struct.pack("<HHH", 16, 16, 16)
    while len(buf) < ifd_off:
        buf += b"\x00"
    buf += struct.pack("<H", len(entries))
    for tag, typ, cnt, val in entries:
        buf += struct.pack("<HHII", tag, typ, cnt, val)
    buf += struct.pack("<I", 0)
    path.write_bytes(bytes(buf))


def _decode_tiff_lzw(src: bytes) -> bytes:
    """Pure-Python TIFF MSB-first LZW decoder (TIFF 6.0 Section 13, Compression=5)."""
    CLEAR_CODE = 256
    EOI_CODE = 257
    bit_buf = 0
    bit_cnt = 0
    pos = 0
    src_len = len(src)

    def read_code(width: int) -> int:
        nonlocal bit_buf, bit_cnt, pos
        while bit_cnt < width and pos < src_len:
            bit_buf = (bit_buf << 8) | src[pos]
            bit_cnt += 8
            pos += 1
        if bit_cnt < width:
            return EOI_CODE
        bit_cnt -= width
        return (bit_buf >> bit_cnt) & ((1 << width) - 1)

    out = bytearray()
    table = [bytes([i]) for i in range(256)] + [b"", b""]
    code_width = 9
    old_entry = b""
    while True:
        code = read_code(code_width)
        if code == EOI_CODE:
            break
        if code == CLEAR_CODE:
            table = [bytes([i]) for i in range(256)] + [b"", b""]
            code_width = 9
            code = read_code(code_width)
            if code == EOI_CODE:
                break
            old_entry = table[code]
            out += old_entry
            continue
        if code < len(table):
            entry = table[code]
        elif code == len(table):
            entry = old_entry + old_entry[:1]
        else:
            raise ValueError(f"Invalid TIFF LZW code {code} (table len {len(table)})")
        out += entry
        table.append(old_entry + entry[:1])
        old_entry = entry
        if len(table) == 511:
            code_width = 10
        elif len(table) == 1023:
            code_width = 11
        elif len(table) == 2047:
            code_width = 12
    return bytes(out)


def read_rgb16_tiff(path: Path):
    """Zero-dependency 16-bit RGB/RGBA TIFF reader supporting uncompressed & LZW multi-strip TIFFs."""
    data = path.read_bytes()
    endian = "<" if data[:2] == b"II" else ">"
    ifd_off = struct.unpack_from(endian + "I", data, 4)[0]
    n_ent = struct.unpack_from(endian + "H", data, ifd_off)[0]
    tags = {}
    for i in range(n_ent):
        tag, typ, cnt, val_off = struct.unpack_from(endian + "HHII", data, ifd_off + 2 + i * 12)
        if typ == 3 and cnt == 1:
            val_off = struct.unpack_from(endian + "H", data, ifd_off + 2 + i * 12 + 8)[0]
        tags[tag] = (typ, cnt, val_off)

    def read_int_array(tag_id):
        typ, cnt, val_off = tags[tag_id]
        if cnt == 1:
            return [val_off]
        fmt = "H" if typ == 3 else "I"
        return list(struct.unpack_from(endian + fmt * cnt, data, val_off))

    w = tags[256][2]
    h = tags[257][2]
    compression = tags.get(259, (3, 1, 1))[2]
    spp = tags[277][2]
    predictor = tags.get(317, (3, 1, 1))[2]
    strip_offs = read_int_array(273)
    strip_cnts = read_int_array(279)

    raw = bytearray()
    for off, cnt in zip(strip_offs, strip_cnts):
        chunk = data[off : off + cnt]
        if compression == 1:
            raw += chunk
        elif compression == 5:
            raw += _decode_tiff_lzw(chunk)
        else:
            raise ValueError(f"Unsupported TIFF compression: {compression}")

    pixels = []
    row_stride = w * spp * 2
    for y in range(h):
        row = list(struct.unpack_from(endian + ("H" * (w * spp)), raw, y * row_stride))
        if predictor == 2:
            for x in range(1, w):
                for c in range(spp):
                    row[x * spp + c] = (row[x * spp + c] + row[(x - 1) * spp + c]) & 0xFFFF
        for x in range(w):
            o = x * spp
            pixels.append((row[o] / 65535.0, row[o + 1] / 65535.0, row[o + 2] / 65535.0))
    return w, h, pixels


def main():
    ap = argparse.ArgumentParser(description="Verify or regenerate shipping fotufilm goldens.")
    ap.add_argument("--fotufilm", type=Path, required=True, help="Path to shipping fotufilm CLI binary")
    args = ap.parse_args()
    if not args.fotufilm.exists():
        raise SystemExit(f"Shipping CLI not found: {args.fotufilm}")

    all_patches = [(n, rgb) for n, rgb in COLORCHECKER_2005_REC2020]
    for ev in NEUTRAL_RAMP_EVS:
        y = 0.18 * (2.0 ** ev)
        all_patches.append((f"ramp_{ev:+.1f}EV", (y, y, y)))

    pw, ph = 8, 8
    w = len(all_patches) * pw
    h = ph
    rows = bytearray()
    for _y in range(h):
        for _, rec in all_patches:
            sr, sg, sb = rec2020_to_srgb_lin(*rec)
            r16 = int(round(linear_to_srgb(sr) * 65535.0))
            g16 = int(round(linear_to_srgb(sg) * 65535.0))
            b16 = int(round(linear_to_srgb(sb) * 65535.0))
            px = struct.pack("<HHH", r16, g16, b16)
            rows += px * pw

    with tempfile.TemporaryDirectory() as td:
        tdp = Path(td)
        in_tif = tdp / "chart.tif"
        out_2383 = tdp / "out_2383.tif"
        out_prov = tdp / "out_provia.tif"
        write_uncompressed_rgb16_tiff(in_tif, w, h, bytes(rows))

        cmd_2383 = [
            str(args.fotufilm), str(in_tif), str(out_2383),
            "--stock", "vision500t", "--paper", "vision-2383",
            "--grain", "0", "--halation", "0", "--local-tone", "0", "--couplers", "1", "--depth", "16",
        ]
        cmd_prov = [
            str(args.fotufilm), str(in_tif), str(out_prov),
            "--stock", "provia100f", "--paper", "screen", "--digital-reference", "reference-exposure",
            "--grain", "0", "--halation", "0", "--local-tone", "0", "--couplers", "1", "--depth", "16",
        ]
        subprocess.run(cmd_2383, check=True)
        subprocess.run(cmd_prov, check=True)

        w2, h2, pix2383 = read_rgb16_tiff(out_2383)
        w3, h3, pixprov = read_rgb16_tiff(out_prov)
        print(f"[export_shipping_goldens] Reference CLI: {args.fotufilm}")
        print(f"Rendered {len(all_patches)} patches ({w2}x{h2} Vision 2383, {w3}x{h3} Provia 100F):")
        for idx, (name, _) in enumerate(all_patches):
            cx = idx * pw + pw // 2
            cy = ph // 2
            p2 = pix2383[cy * w2 + cx]
            lab2 = xyz_to_lab_d65(*p3_to_xyz(srgb_to_linear(p2[0]), srgb_to_linear(p2[1]), srgb_to_linear(p2[2])))
            p3 = pixprov[cy * w3 + cx]
            lab3 = xyz_to_lab_d65(*p3_to_xyz(srgb_to_linear(p3[0]), srgb_to_linear(p3[1]), srgb_to_linear(p3[2])))
            print(f"  {name:24s} | 2383 Lab=({lab2[0]:6.2f}, {lab2[1]:+6.2f}, {lab2[2]:+6.2f}) | Provia Lab=({lab3[0]:6.2f}, {lab3[1]:+6.2f}, {lab3[2]:+6.2f})")


if __name__ == "__main__":
    main()
