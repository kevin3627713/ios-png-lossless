"""Synthetic PNG fixtures; standard-library-only independent decoding."""
import ctypes as C
import struct
import sys
import unittest
import zlib

SIGNATURE = b"\x89PNG\r\n\x1a\n"
ADAM_XY = ((0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
           (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2))
LIB = C.CDLL(sys.argv.pop(1))
PTR = C.POINTER(C.c_uint8)
LIB.png_optimize.argtypes = [PTR, C.c_size_t, C.c_int, C.POINTER(PTR), C.POINTER(C.c_size_t)]
LIB.png_optimize.restype = C.c_int
LIBC = C.CDLL(None)
LIBC.free.argtypes = [C.c_void_p]
LIBC.free.restype = None


def run(png, mode):
    source = (C.c_uint8 * len(png)).from_buffer_copy(png)
    ptr, size = PTR(), C.c_size_t()
    status = LIB.png_optimize(source, len(png), mode, C.byref(ptr), C.byref(size))
    assert len(source) == len(png) and bytes(source) == png
    if status == 1:
        assert ptr and 0 < size.value < len(png)
        try:
            return status, C.string_at(ptr, size.value)
        finally:
            LIBC.free(ptr)
    assert not ptr and size.value == 0
    return status, png


def chunk(tag, body=b""):
    return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", zlib.crc32(tag + body))


def extract(png):
    assert png[:8] == SIGNATURE
    pos = 8
    while pos < len(png):
        n, tag = struct.unpack_from(">I4s", png, pos)
        serialized = png[pos : pos + 12 + n]
        body = serialized[8:-4]
        assert serialized == chunk(tag, body)
        yield tag, body, serialized
        pos += n + 12
    assert pos == len(png)


def ihdr(w=16, h=16, depth=8, kind=6, interlace=0):
    return struct.pack(">IIBBBBB", w, h, depth, kind, 0, 0, interlace)


def file(header, data, before=b"", after=b"", level=0, split=False, stream_padding=b""):
    payload = zlib.compress(data, level) + stream_padding
    image = (chunk(b"IDAT", payload[:7]) + chunk(b"IDAT", payload[7:])) if split else chunk(b"IDAT", payload)
    return SIGNATURE + chunk(b"IHDR", header) + before + image + after + chunk(b"IEND")


def passes(w, h, interlace):
    for x0, y0, dx, dy in ADAM_XY if interlace else ((0, 0, 1, 1),):
        xs, ys = range(x0, w, dx), range(y0, h, dy)
        if xs and ys:
            yield xs, ys


def pixel_bytes(x, y, depth=8, kind=6):
    n = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[kind]
    values = [(x * (i+1) * 167 + y * (i+2) * 41 + 67 * i) % (1 << depth) for i in range(n)]
    if depth == 8:
        return bytes(values)
    return struct.pack(">" + "H" * n, *values)


def decode_filtered(staged, prev, bpp, f):
    out = []
    for j, v in enumerate(staged):
        a = out[j-bpp] if j >= bpp else 0
        b, c = prev[j], prev[j-bpp] if j >= bpp else 0
        if f == 0:
            prediction = 0
        elif f == 1:
            prediction = a
        elif f == 2:
            prediction = b
        elif f == 3:
            prediction = (a + b) // 2
        else:
            assert f == 4
            base = a + b - c
            prediction = min((a, b, c), key=lambda x: abs(base - x))
        out.append((v + prediction) % 256)
    return bytes(out)


def independently_decoded_rows(png):
    chunks = list(extract(png))
    w, h, depth, kind, cmp, method, interlace = struct.unpack(">IIBBBBB", chunks[0][1])
    assert not cmp and not method
    bits = depth * {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[kind]
    stream = b"".join(data for tag, data, _ in chunks if tag == b"IDAT")
    dec = zlib.decompressobj()
    raw = dec.decompress(stream) + dec.flush()
    assert dec.eof and not dec.unused_data
    pos, decoded = 0, []
    for xs, ys in passes(w, h, interlace):
        rowlen = (len(xs) * bits + 7) // 8
        prev = bytes(rowlen)
        for _ in ys:
            row = decode_filtered(raw[pos+1:pos+1+rowlen], prev, (bits+7)//8, raw[pos])
            assert len(row) == rowlen
            pos += 1 + rowlen
            decoded.append(row)
            prev = row
    assert len(raw) == pos
    return decoded


def unfiltered_truecolor(w, h, depth=8, kind=6, interlace=0):
    return b"".join(b"\0" + b"".join(pixel_bytes(x, y, depth, kind) for x in xs)
                    for xs, ys in passes(w, h, interlace) for y in ys)


def unfiltered_indexed(w, h, depth, indexed_values, interlace):
    rows = []
    for xs, ys in passes(w, h, interlace):
        for y in ys:
            out = bytearray((len(xs) * depth + 7) // 8)
            for j, x in enumerate(xs):
                out[j*depth//8] |= indexed_values(x, y) << (8 - depth - (j*depth % 8))
            rows.append(b"\0" + out)
    return b"".join(rows)


def metadata(png):
    return [serialized for tag, _, serialized in extract(png) if tag != b"IDAT"]


class TestPNGCore(unittest.TestCase):
    def assert_smaller_equivalent(self, original):
        expected = independently_decoded_rows(original)
        sizes = [len(original)]
        for mode in range(3):
            status, result = run(original, mode)
            self.assertEqual(status, 1)
            self.assertEqual(metadata(result), metadata(original))
            self.assertEqual(independently_decoded_rows(result), expected)
            sizes.append(len(result))
        self.assertEqual(sizes, sorted(sizes, reverse=True))
        return sizes

    def test_rgba_metadata_and_multiple_idat(self):
        # Synthetic EXIF and a safe-to-copy private ancillary chunk.
        exif = b"II\x2a\0\x08\0\0\0\0\0\0\0\0\0"
        before = (chunk(b"sRGB", b"\x00") + chunk(b"gAMA", struct.pack(">I", 45455)) +
                  chunk(b"eXIf", exif) + chunk(b"vpAg", b"preserve verbatim") +
                  chunk(b"pHYs", struct.pack(">IIB", 11811, 11811, 1)))
        after = chunk(b"tEXt", b"Author\0Synthetic fixture") + chunk(b"iTXt", b"Note\0\0\0\0\0fixture")
        png = file(ihdr(96, 48), unfiltered_truecolor(96, 48), before, after, split=True)
        a, fast, balanced, maximum = self.assert_smaller_equivalent(png)
        self.assertLess(balanced, fast)
        self.assertLess(maximum, a // 4)

    def test_16_bit_interlaced_and_tiny_passes(self):
        for w, h in ((1, 7), (7, 1), (65, 39)):
            png = file(ihdr(w, h, 16, 6, 1), unfiltered_truecolor(w, h, 16, 6, 1))
            with self.subTest(w=w, h=h):
                self.assert_smaller_equivalent(png)

    def test_indexed_and_subbyte_rows(self):
        for depth, colors in ((1, 2), (2, 3), (4, 9), (8, 23)):
            palette = bytes(i % 256 for i in range(colors * 3))
            before = chunk(b"PLTE", palette) + chunk(b"tRNS", bytes([0, 128]))
            w, h = (53, 38)
            for interlace in [0, 1]:
                raw = unfiltered_indexed(w, h, depth, lambda x,y: (x+y)%colors, interlace)
                self.assert_smaller_equivalent(file(ihdr(w, h, depth, 3, interlace), raw, before))

    def test_fast_never_increases_and_identical_skip(self):
        # 2-byte zlib header, 4-byte DEFLATE, 4-byte Adler-32.
        data = bytes.fromhex("78016300010000050001")
        self.assertEqual(zlib.decompress(data), bytes(5))
        png = SIGNATURE + chunk(b"IHDR", ihdr(1, 1)) + chunk(b"IDAT", data) + chunk(b"IEND")
        for mode in range(3):
            self.assertEqual(run(png, mode), (0, png))

    def test_never_rewrites_animation_signature_or_unknown_unsafe_data(self):
        raw = unfiltered_truecolor(16, 16)
        for tag in [b"acTL", b"fcTL", b"fdAT", b"dSIG", b"vpAG", b"VpAg", b"vpag"]:
            image = file(ihdr(), raw, before=chunk(tag, b"opaque original"))
            self.assertEqual(run(image, 2), (2, image))
        # Apple's nonstandard CgBI variant before IHDR is also untouched.
        apple = SIGNATURE + chunk(b"CgBI") + file(ihdr(), raw)[8:]
        self.assertEqual(run(apple, 2), (2, apple))
        padded = file(ihdr(), raw, stream_padding=b"\0\0")
        self.assertEqual(run(padded, 2), (2, padded))

    def test_corrupt_crc_filters_and_sizes_never_rewrite(self):
        raw = unfiltered_truecolor(16, 16)
        valid = file(ihdr(), raw)
        corrupt = bytearray(valid)
        corrupt[-1] ^= 1
        bogus = [
            bytes(corrupt), valid[:-4], b"not a PNG", file(ihdr(), bytes([5]) + raw[1:]),
            file(ihdr(), raw[:-1]), file(ihdr(), raw + b"\0"), file(ihdr(depth=5), raw),
            file(ihdr(1, 1, 4, 3), b"\0\x20", before=chunk(b"PLTE", b"\0\0\0")),
            SIGNATURE + chunk(b"IHDR", ihdr()) + chunk(b"IDAT", b"\0") + chunk(b"IEND"),
            SIGNATURE + chunk(b"IHDR", ihdr()) + chunk(b"IDAT", b"\0") + chunk(b"tEXt", b"A\0B") +
            chunk(b"IDAT", b"\0") + chunk(b"IEND"),
        ]
        for image in bogus:
            self.assertEqual(run(image, 2), (-1, image))

    def test_size_limits_skip(self):
        png = file(ihdr(60000, 60000, 16, 6), b"one tiny payload")
        self.assertEqual(run(png, 2), (3, png))


if __name__ == "__main__":
    unittest.main(verbosity=2)
