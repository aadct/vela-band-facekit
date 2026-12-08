"""RGB565+Alpha RLE encoder, decoder, and strict verifier for 0x00000406 image blocks."""

from __future__ import annotations

import struct
from PIL import Image

IMAGE_FORMAT_RLE_565A = 0x00000406
RLE_STREAM_MAGIC = b"\xe0\x21\xa5\x5a"


def encode_rle_image(im: Image.Image) -> bytes:
    """Encode a PIL Image into a 0x00000406 RGB565+Alpha RLE binary block."""
    rgba = im.convert("RGBA")
    w, h = rgba.size
    raw = rgba.tobytes()

    pixels: list[tuple[int, int, int]] = []
    for i in range(0, len(raw), 4):
        r, g, b, a = raw[i], raw[i + 1], raw[i + 2], raw[i + 3]
        if a == 0:
            r = g = b = 0
        rgb565 = ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
        pixels.append((rgb565 & 0xFF, (rgb565 >> 8) & 0xFF, a))

    rle = bytearray(RLE_STREAM_MAGIC) + struct.pack("<I", ((w * h * 3) << 4) | 3)
    total = len(pixels)
    i = 0
    while i < total:
        run = 1
        while i + run < total and run < 127 and pixels[i + run] == pixels[i]:
            run += 1
        if run >= 2:
            rle.append(run)
            rle.extend(pixels[i])
            i += run
        else:
            lit_start = i
            lit_len = 0
            while i < total and lit_len < 127:
                if i + 1 < total and pixels[i] == pixels[i + 1] and lit_len > 0:
                    break
                i += 1
                lit_len += 1
            rle.append(0x80 | lit_len)
            for j in range(lit_start, lit_start + lit_len):
                rle.extend(pixels[j])

    header = struct.pack("<III", IMAGE_FORMAT_RLE_565A, w | (h << 16), len(rle))
    return header + bytes(rle)


def decode_rle_image(blk: bytes) -> tuple[int, int, bytes]:
    """Decode a 0x00000406 RLE block and return (width, height, raw_rgb565a_bytes)."""
    if len(blk) < 20:
        raise ValueError(f"RLE block too short: {len(blk)} bytes")
    fmt, dims, rle_len = struct.unpack_from("<III", blk, 0)
    if fmt != IMAGE_FORMAT_RLE_565A:
        raise ValueError(f"Unexpected image format 0x{fmt:08X}, expected 0x{IMAGE_FORMAT_RLE_565A:08X}")
    w, h = dims & 0xFFFF, dims >> 16
    if len(blk) != 12 + rle_len:
        raise ValueError(f"RLE length mismatch: block={len(blk)}, header={12 + rle_len}")
    if blk[12:16] != RLE_STREAM_MAGIC:
        raise ValueError(f"Invalid RLE stream magic: {blk[12:16].hex()}")

    raw_hdr = struct.unpack_from("<I", blk, 16)[0]
    expected_hdr = ((w * h * 3) << 4) | 3
    if raw_hdr != expected_hdr:
        raise ValueError(f"Invalid RLE pixel stream size tag: 0x{raw_hdr:08X} != 0x{expected_hdr:08X}")

    out = bytearray()
    pos = 20
    pix = 0
    while pos < len(blk):
        ctrl = blk[pos]
        pos += 1
        if ctrl == 0:
            raise ValueError(f"Invalid zero control byte at offset {pos - 1}")
        if ctrl & 0x80:
            cnt = ctrl & 0x7F
            end = pos + 3 * cnt
            if cnt == 0 or end > len(blk):
                raise ValueError(f"Truncated literal RLE run at offset {pos - 1}")
            out.extend(blk[pos:end])
            pos = end
        else:
            cnt = ctrl
            end = pos + 3
            if end > len(blk):
                raise ValueError(f"Truncated repeat RLE run at offset {pos - 1}")
            out.extend(blk[pos:end] * cnt)
            pos = end
        pix += cnt

    if pos != len(blk) or pix != w * h:
        raise ValueError(f"RLE pixel count mismatch: decoded={pix}, expected={w * h}")
    return w, h, bytes(out)


def verify_rle_image(blk: bytes, exp_w: int | None = None, exp_h: int | None = None) -> tuple[int, int]:
    """Validate an RLE image block and optionally assert exact pixel dimensions."""
    w, h, _ = decode_rle_image(blk)
    if exp_w is not None and exp_h is not None and (w, h) != (exp_w, exp_h):
        raise ValueError(f"Image size mismatch: got {(w, h)}, expected {(exp_w, exp_h)}")
    return w, h
