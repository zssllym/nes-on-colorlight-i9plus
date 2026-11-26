#!/usr/bin/env python3
"""Convert the testbench's PPM dump to a PNG - pure Python, no dependencies.

    python3 sim/osd/ppm2png.py sim/osd/out_menu.ppm sim/osd/out_menu.png [scale]

The testbench writes binary PPM (P6) because that is the one image format an
HDL simulator can emit with nothing but $fwrite; this script turns it into the
PNG named on the command line so the rendered menu can be eyeballed in any
image viewer.  `scale` (default 1) replicates pixels, which makes the 8x8
characters easier to read (sim/osd/run.sh also writes a 3x version).

PNG is written with zlib (stdlib) using ordinary deflate compression, so no
PIL / ImageMagick is needed.
"""
import struct
import sys
import zlib


def read_ppm(path):
    with open(path, "rb") as f:
        data = f.read()
    if not data.startswith(b"P6"):
        raise SystemExit("%s: not a binary (P6) PPM" % path)
    # header: P6 <whitespace> width height maxval, then a single raw byte per
    # sample; tolerate comments and any whitespace between the fields.
    pos = 2
    fields = []
    while len(fields) < 3:
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            while data[pos:pos + 1] not in (b"\n", b""):
                pos += 1
            continue
        start = pos
        while not data[pos:pos + 1].isspace():
            pos += 1
        fields.append(int(data[start:pos]))
    pos += 1
    w, h, maxval = fields
    if maxval != 255:
        raise SystemExit("%s: only 8-bit PPM is supported" % path)
    pixels = data[pos:pos + w * h * 3]
    if len(pixels) != w * h * 3:
        raise SystemExit("%s: truncated (%d of %d bytes)"
                         % (path, len(pixels), w * h * 3))
    return w, h, pixels


def write_png(path, w, h, rgb):
    """rgb: bytes, w*h*3, row major top to bottom."""
    raw = bytearray()
    stride = w * 3
    for y in range(h):
        raw.append(0)                            # filter type 0 (None)
        raw += rgb[y * stride:(y + 1) * stride]

    def chunk(typ, payload):
        return (struct.pack(">I", len(payload)) + typ + payload
                + struct.pack(">I", zlib.crc32(typ + payload) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)   # 8-bit RGB
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", ihdr)
           + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
           + chunk(b"IEND", b""))
    with open(path, "wb") as f:
        f.write(png)


def scale_nearest(w, h, rgb, n):
    if n == 1:
        return w, h, rgb
    out = bytearray(w * n * h * n * 3)
    stride_in = w * 3
    stride_out = w * n * 3
    for y in range(h):
        row = bytearray()
        src = rgb[y * stride_in:(y + 1) * stride_in]
        for x in range(w):
            row += src[x * 3:x * 3 + 3] * n
        for k in range(n):
            off = (y * n + k) * stride_out
            out[off:off + stride_out] = row
    return w * n, h * n, bytes(out)


def main():
    if len(sys.argv) < 3:
        raise SystemExit("usage: ppm2png.py in.ppm out.png [scale]")
    src, dst = sys.argv[1], sys.argv[2]
    n = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    w, h, rgb = read_ppm(src)
    w, h, rgb = scale_nearest(w, h, rgb, n)
    write_png(dst, w, h, rgb)
    print("wrote %s (%dx%d%s)" % (dst, w, h, "" if n == 1 else ", %dx" % n))


if __name__ == "__main__":
    main()
