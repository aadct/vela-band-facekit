"""Clean-room binary packer and validator for Xiaomi Smart Band 9/10/11 (5A A5 34 12) watchfaces."""

from __future__ import annotations

import re
import struct
from PIL import Image

from .rle import encode_rle_image, verify_rle_image

PACK_MAGIC = 0x1234A55A
HEADER_SIZE = 0xA8
FACE_HEADER_SIZE = 0x58
HEADER_FLAG_10 = 0x00000800

FLAG_MULTI_STYLE = 0x02
FLAG_HAS_AOD = 0x04
FLAG_HAS_RPK = 0x10

# Native Sec[9] 8-byte application dispatch codes verified for Smart Band 10/11
# (note bit 0x10 set in byte[3], which older generators omit).
APP_CODES: dict[str, bytes] = {
    "hr":       b"\x01\x00\x53\x10\x00\x00\x00\x00",  # Heart Rate (HRM)
    "spo2":     b"\x01\x00\xe3\x10\x00\x00\x00\x00",  # Blood Oxygen (SpO2)
    "steps":    b"\x01\x00\x33\x11\x00\x00\x00\x00",  # Steps / Daily Activity
    "calories": b"\x01\x00\x33\x11\x00\x00\x00\x00",  # Calories / Daily Activity
    "stress":   b"\x01\x00\x43\x10\x00\x00\x00\x00",  # Stress
    "sleep":    b"\x01\x00\xc3\x10\x00\x00\x00\x00",  # Sleep
    "battery":  b"\x01\x00\xa3\x11\x00\x00\x00\x00",  # Battery / Power
    "weather":  b"\x01\x00\x13\x12\x00\x00\x00\x00",  # Weather
    "timer":    b"\x01\x00\x63\x12\x00\x00\x00\x00",  # Timer
    "alarm":    b"\x01\x00\x83\x12\x00\x00\x00\x00",  # Alarm
    "vitality": b"\x01\x00\x63\x13\x00\x00\x00\x00",  # Vitality Score
    "calendar": b"\x01\x00\x53\x14\x00\x00\x00\x00",  # Calendar / Date
}


def align4(n: int) -> int:
    """Round byte length up to a 4-byte boundary."""
    return (n + 3) & ~3


def tap_zones_for_style(slots: tuple[str, str, str]) -> list[tuple[str, str, int, int, int, int]]:
    """Return Aero HP native Sec[9] tap zones (name, app_key, x, y, w, h) for a 3-slot preset."""
    s1, s2, s3 = slots
    return [
        ("tap_date", "calendar", 44, 46, 124, 24),
        ("tap_hp",   "sleep",    12, 224, 188, 146),
        ("tap_s1",   s1,         12, 380, 90, 42),
        ("tap_s2",   s2,         110, 380, 90, 42),
        ("tap_s3",   s3,         33, 430, 146, 40),
    ]


def validate_lua_syntax_balance(source: str, filename: str = "<lua>") -> list[str]:
    """Check balanced delimiters and block keywords in Lua source (comments/strings stripped)."""
    errors: list[str] = []
    n = len(source)
    i = 0
    tokens: list[tuple[str, str]] = []

    while i < n:
        ch = source[i]
        # Line or long block comments
        if ch == "-" and i + 1 < n and source[i + 1] == "-":
            i += 2
            if i < n and source[i] == "[":
                eq = 0
                j = i + 1
                while j < n and source[j] == "=":
                    eq += 1
                    j += 1
                if j < n and source[j] == "[":
                    end_tag = "]" + ("=" * eq) + "]"
                    pos = source.find(end_tag, j + 1)
                    i = (pos + len(end_tag)) if pos != -1 else n
                    continue
            nl = source.find("\n", i)
            i = (nl + 1) if nl != -1 else n
            continue

        # Short strings
        if ch in ('"', "'"):
            quote = ch
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if source[i] == quote:
                    i += 1
                    break
                i += 1
            continue

        # Long strings [[...]] / [=[...]=]
        if ch == "[" and i + 1 < n and source[i + 1] in ("[", "="):
            eq = 0
            j = i + 1
            while j < n and source[j] == "=":
                eq += 1
                j += 1
            if j < n and source[j] == "[":
                end_tag = "]" + ("=" * eq) + "]"
                pos = source.find(end_tag, j + 1)
                i = (pos + len(end_tag)) if pos != -1 else n
                continue

        if ch in "(){}[]":
            tokens.append(("delim", ch))
            i += 1
            continue

        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (source[j].isalnum() or source[j] == "_"):
                j += 1
            word = source[i:j]
            # Ignore table field access like `obj.end` or `obj:end`
            prev_ch = source[i - 1] if i > 0 else ""
            if prev_ch not in (".", ":"):
                tokens.append(("word", word))
            i = j
            continue

        i += 1

    delim_stack: list[str] = []
    block_stack: list[str] = []
    match_delim = {")": "(", "}": "{", "]": "["}
    openers = {"function", "if", "for", "while", "repeat"}

    for idx, (kind, val) in enumerate(tokens):
        if kind == "delim":
            if val in "({[":
                delim_stack.append(val)
            else:
                if not delim_stack or delim_stack[-1] != match_delim[val]:
                    errors.append(f"{filename}: unmatched closing '{val}'")
                else:
                    delim_stack.pop()
        elif kind == "word":
            if val in openers:
                block_stack.append(val)
            elif val == "do":
                # 'do' only starts a standalone block if not immediately closing 'for'/'while' header
                prev_word = tokens[idx - 1][1] if idx > 0 else ""
                # Walk back to see if an unclosed for/while header is active; simplest reliable check:
                if not block_stack or block_stack[-1] not in ("for", "while"):
                    block_stack.append("do")
            elif val == "until":
                if not block_stack or block_stack[-1] != "repeat":
                    errors.append(f"{filename}: 'until' without matching 'repeat'")
                else:
                    block_stack.pop()
            elif val == "end":
                if not block_stack or block_stack[-1] == "repeat":
                    errors.append(f"{filename}: stray 'end'")
                else:
                    block_stack.pop()

    if delim_stack:
        errors.append(f"{filename}: unclosed delimiter(s): {''.join(delim_stack)}")
    if block_stack:
        errors.append(f"{filename}: unclosed block(s): {', '.join(block_stack)}")
    return errors


def pack_multistyle_watchface(
    face_id: str,
    title: str,
    files: list[tuple[str, bytes]],
    styles: list[tuple[str, tuple[str, str, str]]],
    preview_tail: bytes,
    tap_builder=tap_zones_for_style,
) -> bytes:
    """Pack a multi-style 5A A5 34 12 binary watchface with deduplicated Sec[5]/Sec[2] and Sec[9] taps."""
    if not styles:
        raise ValueError("At least one style entry is required")

    files = sorted(files, key=lambda x: x[0].encode("ascii"))
    file_index = {name: i for i, (name, _) in enumerate(files)}
    face_count = len(styles)

    unique_dims = sorted({(w, h) for _, sl in styles for _, _, _, _, w, h in tap_builder(sl)})
    dim_to_img_idx = {dims: i for i, dims in enumerate(unique_dims)}
    img_blobs = [encode_rle_image(Image.new("RGBA", (w, h), (0, 0, 0, 0))) for (w, h) in unique_dims]

    tbl_start = HEADER_SIZE + face_count * FACE_HEADER_SIZE
    per_face_info = []
    cur_tbl = tbl_start
    for lua_name, slots in styles:
        key = f"lua/{lua_name}"
        if key not in file_index:
            raise KeyError(f"Style launcher {key} missing from files list")
        taps = tap_builder(slots)
        cnt0 = 1 + len(taps)
        cnt2 = len(unique_dims)
        cnt5 = len(files)
        cnt9 = len(taps)

        off0 = cur_tbl
        off1 = off0 + cnt0 * 16
        off2 = off1
        off3 = off2 + cnt2 * 16
        off4 = off3
        off5 = off4
        off6 = off5 + cnt5 * 16
        off7 = off6
        off8 = off7
        off9 = off8
        cur_tbl = off9 + cnt9 * 16

        per_face_info.append({
            "lua_idx": file_index[key],
            "taps": taps,
            "offs": (off0, off1, off2, off3, off4, off5, off6, off7, off8, off9),
            "cnts": (cnt0, 0, cnt2, 0, 0, cnt5, 0, 0, 0, cnt9),
        })

    offset_data = align4(cur_tbl)
    payloads = bytearray(b"\x00" * (offset_data - cur_tbl))
    tables = bytearray()

    file_locs: list[tuple[int, int]] = []
    for rel_name, data in files:
        name_b = rel_name.encode("ascii")
        if len(name_b) >= 256 or len(data) >= 0xFFFFFF:
            raise ValueError(f"Asset {rel_name} exceeds header limits")
        entry = struct.pack("<I", (len(name_b) << 24) | len(data)) + (b"\x00" * 16) + name_b + data
        off = offset_data + len(payloads)
        payloads.extend(entry)
        payloads.extend(b"\x00" * ((-len(entry)) & 3))
        file_locs.append((off, len(entry)))

    img_locs: list[tuple[int, int]] = []
    for blk in img_blobs:
        off = offset_data + len(payloads)
        payloads.extend(blk)
        payloads.extend(b"\x00" * ((-len(blk)) & 3))
        img_locs.append((off, len(blk)))

    for info in per_face_info:
        taps = info["taps"]
        lua_idx = info["lua_idx"]

        s0_rows = bytearray()
        el_entries = [(0x05000000 | lua_idx, 0, 0)] + [
            (0x09000000 | ti, tx, ty) for ti, (_, _, tx, ty, _, _) in enumerate(taps)
        ]
        for ei, (tgt_id, ex, ey) in enumerate(el_entries):
            eoff = offset_data + len(payloads)
            payloads.extend(struct.pack("<IhhII", tgt_id, ex, ey, 0, 0))
            s0_rows.extend(struct.pack("<4I", ei, 0, eoff, 16))

        s2_rows = bytearray()
        for ii, (ioff, isz) in enumerate(img_locs):
            s2_rows.extend(struct.pack("<4I", 0x02000000 | ii, 0, ioff, isz))

        s5_rows = bytearray()
        for li, (foff, fsz) in enumerate(file_locs):
            s5_rows.extend(struct.pack("<4I", 0x05000000 | li, 0, foff, fsz))

        s9_rows = bytearray()
        for ti, (tname, app_key, _, _, tw, th) in enumerate(taps):
            if app_key not in APP_CODES:
                raise KeyError(f"Unknown app key '{app_key}'")
            img_id = 0x02000000 | dim_to_img_idx[(tw, th)]
            name40 = tname.encode("ascii")[:39].ljust(40, b"\x00")
            act = name40 + APP_CODES[app_key] + struct.pack("<IHH", img_id, tw, th)
            aoff = offset_data + len(payloads)
            payloads.extend(act)
            s9_rows.extend(struct.pack("<4I", 0x09000000 | ti, 0, aoff, 56))

        tables.extend(s0_rows)
        tables.extend(s2_rows)
        tables.extend(s5_rows)
        tables.extend(s9_rows)

    preview_offset = offset_data + len(payloads)
    payloads.extend(preview_tail)
    payloads.extend(b"\x00" * ((-len(preview_tail)) & 3))

    hdr = bytearray(HEADER_SIZE)
    struct.pack_into("<I", hdr, 0x00, PACK_MAGIC)
    struct.pack_into("<I", hdr, 0x10, HEADER_FLAG_10)
    hdr[0x1C] = face_count
    hdr[0x1E] = FLAG_MULTI_STYLE if face_count > 1 else 0
    struct.pack_into("<I", hdr, 0x20, preview_offset)

    id_b = face_id.encode("ascii")[:63]
    title_b = title.encode("utf-8")[:63]
    hdr[0x28 : 0x28 + len(id_b)] = id_b
    hdr[0x68 : 0x68 + len(title_b)] = title_b

    fhs = bytearray()
    for fi, info in enumerate(per_face_info):
        fh = bytearray(FACE_HEADER_SIZE)
        struct.pack_into("<I", fh, 0x00, 0)
        struct.pack_into("<I", fh, 0x04, preview_offset if fi == 0 else 0)
        for s_idx in range(10):
            struct.pack_into("<II", fh, 8 + s_idx * 8, info["cnts"][s_idx], info["offs"][s_idx])
        fhs.extend(fh)

    out = bytes(hdr) + bytes(fhs) + bytes(tables) + bytes(payloads)
    assert len(hdr) + len(fhs) + len(tables) == offset_data
    return out


def verify_watchface_binary(
    blob: bytes,
    expected_styles: list[tuple[str, tuple[str, str, str]]] | None = None,
    check_lua: bool = True,
    tap_builder=tap_zones_for_style,
) -> dict:
    """Validate structure, section tables, RLE assets, Sec[9] taps, and Lua lexical balance."""
    if len(blob) < HEADER_SIZE + FACE_HEADER_SIZE:
        raise ValueError(f"Binary too small: {len(blob)} bytes")

    def u32(o: int) -> int:
        return struct.unpack_from("<I", blob, o)[0]

    magic = u32(0x00)
    if magic != PACK_MAGIC:
        raise ValueError(f"Bad magic: 0x{magic:08X}")
    if u32(0x10) != HEADER_FLAG_10:
        raise ValueError(f"Unexpected header flag at 0x10: 0x{u32(0x10):08X}")

    face_count = blob[0x1C]
    setup_flags = blob[0x1E]
    prv_off = u32(0x20)
    face_id = blob[0x28:0x68].split(b"\x00", 1)[0].decode("ascii", errors="replace")
    title = blob[0x68:0xA8].split(b"\x00", 1)[0].decode("utf-8", errors="replace")

    if face_count < 1:
        raise ValueError("face_count must be >= 1")
    if expected_styles is not None:
        if face_count != len(expected_styles):
            raise ValueError(f"face_count={face_count} != {len(expected_styles)}")
        exp_flag = FLAG_MULTI_STYLE if len(expected_styles) > 1 else 0
        if setup_flags != exp_flag:
            raise ValueError(f"setup_flags=0x{setup_flags:02X} != 0x{exp_flag:02X}")

    if not (HEADER_SIZE < prv_off < len(blob)):
        raise ValueError(f"Invalid preview_offset 0x{prv_off:X}")

    lua_files_checked: set[str] = set()
    tap_total = 0

    for fi in range(face_count):
        fb = HEADER_SIZE + fi * FACE_HEADER_SIZE
        f_prv = u32(fb + 4)
        if f_prv != (prv_off if fi == 0 else 0):
            raise ValueError(f"Face[{fi}] preview pointer mismatch: 0x{f_prv:X}")

        secs = [struct.unpack_from("<II", blob, fb + 8 + s * 8) for s in range(10)]
        cnt0, off0 = secs[0]
        cnt2, off2 = secs[2]
        cnt5, off5 = secs[5]
        cnt9, off9 = secs[9]

        sec5_map: dict[int, str] = {}
        for r in range(cnt5):
            id_, _, doff, dsz = struct.unpack_from("<4I", blob, off5 + r * 16)
            if id_ != (0x05000000 | r):
                raise ValueError(f"Face[{fi}] Sec[5][{r}] bad id 0x{id_:08X}")
            fh = u32(doff)
            nl, dl = fh >> 24, fh & 0xFFFFFF
            if align4(20 + nl + dl) != align4(dsz):
                raise ValueError(f"Face[{fi}] Sec[5][{r}] size mismatch")
            fname = blob[doff + 20 : doff + 20 + nl].decode("ascii")
            sec5_map[id_] = fname
            if check_lua and fname.endswith(".lua") and fname not in lua_files_checked:
                src = blob[doff + 20 + nl : doff + 20 + nl + dl].decode("utf-8")
                errs = validate_lua_syntax_balance(src, fname)
                if errs:
                    raise ValueError("; ".join(errs))
                lua_files_checked.add(fname)

        sec2_dims: dict[int, tuple[int, int]] = {}
        for r in range(cnt2):
            id_, _, doff, dsz = struct.unpack_from("<4I", blob, off2 + r * 16)
            if id_ != (0x02000000 | r):
                raise ValueError(f"Face[{fi}] Sec[2][{r}] bad id 0x{id_:08X}")
            sec2_dims[id_] = verify_rle_image(blob[doff : doff + dsz])

        sec9_info: dict[int, tuple[bytes, int, int]] = {}
        for r in range(cnt9):
            id_, _, doff, dsz = struct.unpack_from("<4I", blob, off9 + r * 16)
            if id_ != (0x09000000 | r) or dsz != 56:
                raise ValueError(f"Face[{fi}] Sec[9][{r}] invalid record")
            app_code = blob[doff + 40 : doff + 48]
            img_id, tw, th = struct.unpack_from("<IHH", blob, doff + 48)
            if img_id in sec2_dims and sec2_dims[img_id] != (tw, th):
                raise ValueError(f"Face[{fi}] Sec[9][{r}] image size mismatch")
            sec9_info[id_] = (app_code, tw, th)
            tap_total += 1

        exp_slots = expected_styles[fi] if expected_styles is not None else None
        exp_taps = tap_builder(exp_slots[1]) if exp_slots is not None else None
        for r in range(cnt0):
            id_, _, doff, dsz = struct.unpack_from("<4I", blob, off0 + r * 16)
            if id_ != r or dsz != 16:
                raise ValueError(f"Face[{fi}] Sec[0][{r}] bad record")
            tgt, ex, ey, w8, w12 = struct.unpack_from("<IhhII", blob, doff)
            if w8 != 0 or w12 != 0:
                raise ValueError(f"Face[{fi}] Sec[0][{r}] non-zero reserved words")
            if exp_slots is not None and exp_taps is not None:
                if r == 0:
                    if sec5_map.get(tgt) != f"lua/{exp_slots[0]}" or (ex, ey) != (0, 0):
                        raise ValueError(f"Face[{fi}] root Lua entry mismatch")
                else:
                    _, app_key, tx, ty, tw, th = exp_taps[r - 1]
                    if (ex, ey) != (tx, ty) or sec9_info.get(tgt) != (APP_CODES[app_key], tw, th):
                        raise ValueError(f"Face[{fi}] tap[{r-1}] mismatch")

    prv_len = u32(prv_off + 8)
    if align4(prv_off + 12 + prv_len) != len(blob):
        raise ValueError("Preview tail length does not align to EOF")
    pw, ph = verify_rle_image(blob[prv_off : prv_off + 12 + prv_len])

    return {
        "face_id": face_id,
        "title": title,
        "face_count": face_count,
        "setup_flags": setup_flags,
        "preview_size": (pw, ph),
        "lua_files": sorted(lua_files_checked),
        "tap_records": tap_total,
        "size_bytes": len(blob),
    }
