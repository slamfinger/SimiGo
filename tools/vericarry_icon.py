#!/usr/bin/env python3
"""Draw the VeriCarry product glyph as a PNG (Linux desktop) or ICO (Windows).

Usage: vericarry_icon.py <png|ico> <output> [size]

The glyph is the same circle-and-"S" the tray publishes through StatusNotifier:
a 5x7 bitmap scaled into a filled circle. One definition here keeps the Linux
desktop entry, the Windows shortcut icon and the DBus pixmap looking alike.
"""

import struct
import sys
import zlib

GLYPH = [
    [0, 1, 1, 1, 0],
    [1, 0, 0, 0, 1],
    [1, 0, 0, 0, 0],
    [0, 1, 1, 1, 0],
    [0, 0, 0, 0, 1],
    [1, 0, 0, 0, 1],
    [0, 1, 1, 1, 0],
]


def pixels(size):
    """Top-down rows of RGBA tuples for a size x size icon."""
    scale = max(1, size // 11)
    glyph_width, glyph_height = 5 * scale, 7 * scale
    glyph_x, glyph_y = (size - glyph_width) // 2, (size - glyph_height) // 2
    center = (size - 1) / 2.0
    radius = size / 2.0 - 0.5
    rows = []
    for y in range(size):
        row = []
        for x in range(size):
            dx, dy = x - center, y - center
            if dx * dx + dy * dy <= radius * radius:
                pixel = (31, 78, 121, 255)
            else:
                pixel = (0, 0, 0, 0)
            if glyph_x <= x < glyph_x + glyph_width and glyph_y <= y < glyph_y + glyph_height:
                if GLYPH[(y - glyph_y) // scale][(x - glyph_x) // scale]:
                    pixel = (255, 255, 255, 255)
            row.append(pixel)
        rows.append(row)
    return rows


def png_bytes(size):
    rows = pixels(size)
    raw = b"".join(
        b"\x00" + b"".join(bytes((r, g, b, a)) for r, g, b, a in row)
        for row in rows
    )

    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))

    out = b"\x89PNG\r\n\x1a\n"
    out += chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
    out += chunk(b"IDAT", zlib.compress(raw, 9))
    out += chunk(b"IEND", b"")
    return out


def ico_entry(size):
    """A 32-bit BMP/DIB icon entry (BGRA rows bottom-up + 1-bit AND mask)."""
    rows = pixels(size)
    mask_row_bytes = ((size + 31) // 32) * 4
    xor = bytearray()
    mask = bytearray()
    for row in reversed(rows):
        for r, g, b, a in row:
            xor += bytes((b, g, r, a))
        bits = bytearray(mask_row_bytes)
        for x, (_, _, _, a) in enumerate(row):
            if a == 0:
                bits[x // 8] |= 0x80 >> (x % 8)
        mask += bits
    header = struct.pack(
        "<IiiHHIIiiII",
        40,          # biSize
        size,        # biWidth
        size * 2,    # biHeight (XOR + AND masks)
        1,           # biPlanes
        32,          # biBitCount
        0,           # biCompression = BI_RGB
        len(xor) + len(mask),
        0, 0, 0, 0,
    )
    return header + bytes(xor) + bytes(mask)


def ico_bytes(sizes):
    entries = [(size, ico_entry(size)) for size in sizes]
    header = struct.pack("<HHH", 0, 1, len(entries))
    offset = 6 + 16 * len(entries)
    directory = bytearray()
    payload = bytearray()
    for size, data in entries:
        directory += struct.pack(
            "<BBBBHHII",
            0 if size >= 256 else size,
            0 if size >= 256 else size,
            0, 0, 1, 32, len(data), offset,
        )
        payload += data
        offset += len(data)
    return header + bytes(directory) + bytes(payload)


def main(argv):
    if len(argv) < 3 or argv[1] not in ("png", "ico"):
        raise SystemExit("usage: vericarry_icon.py <png|ico> <output> [size]")
    kind, path = argv[1], argv[2]
    if kind == "png":
        size = int(argv[3]) if len(argv) > 3 else 64
        data = png_bytes(size)
    else:
        sizes = [int(s) for s in argv[3].split(",")] if len(argv) > 3 else [16, 32, 48, 64]
        data = ico_bytes(sizes)
    with open(path, "wb") as handle:
        handle.write(data)


if __name__ == "__main__":
    main(sys.argv)
