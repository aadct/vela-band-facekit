# `5A A5 34 12` Binary Watchface Format Specification

Clean-room specification of the little-endian binary watchface container (`magic = 0x1234A55A`) used by Xiaomi Smart Band 9 / 10 / 11 and compatible VelaOS wearables.

> **Disclaimer:** Documented independently for interoperability with user-owned hardware. `.bin` and `.face` files share the exact same raw binary layout; only the filename extension differs across installers.

---

## 1. Display Geometry Reference

| Target Device | Device ID | Resolution | Corner Radius | Notes |
| --- | --- | --- | --- | --- |
| Smart Band 9 | `366` | `192 x 490` | `R = 90 px` | Capsule display |
| Smart Band 10 / 11 | `466` | `212 x 520` | `R = 106 px` | Top arc center `(106, 106)`, bottom `(106, 414)` |
| Smart Band 10 Pro | `567` | `336 x 480` | `R = 28 px` | Rectangular rounded |
| Watch S3 / S4 / S5 | `362` / `462` / `562` | `466 x 466` | `R = 233 px` | Circular |

For `212 x 520` capsule displays, keep interactive/text content at least `10-12 px` inside the `R = 106` top and bottom arcs (`y < 106` and `y > 414`).

---

## 2. Main Header (`0x000..0x0A8`, 168 bytes)

| Offset | Type | Description |
| --- | --- | --- |
| `0x00` | `u32` | Magic `0x1234A55A` (bytes `5A A5 34 12`) |
| `0x06` | `u8` | Frame mode flag (`0` standard for Band 10/11, `1` smooth second flag on select watches) |
| `0x10` | `u32` | Constant `0x00000800` |
| `0x16` | `u8` | `0` standard layout, `1` extended palette layout |
| `0x1C` | `u8` | `faceCount` (number of selectable styles + AOD faces) |
| `0x1E` | `u8` | Feature bitflags: `0x02` = multi-style gear switcher enabled, `0x04` = has AOD, `0x10` = includes `.rpk` |
| `0x20` | `u32` | `previewOffset` (offset of the trailing preview image block) |
| `0x28..0x68` | `char[64]` | ASCII Watchface ID, NUL-padded (must be unique per face to avoid overwriting installed faces) |
| `0x68..0xA8` | `char[64]` | UTF-8 Watchface Title, NUL-padded |

---

## 3. Face Headers (`0xA8 + i * 0x58`, 88 bytes each)

For each face index `i` in `0 .. faceCount - 1`:

| Offset | Type | Description |
| --- | --- | --- |
| `+0x00` | `u32` | `0` for normal faces, `0x80000000` for AOD face |
| `+0x04` | `u32` | `previewOffset` for `Face[0]`, `0` for `Face[1..N-1]` |
| `+0x08..+0x58` | `10 x (u32 count, u32 tableOffset)` | Directory entries for `Sec[0]..Sec[9]` |

### Section Directory Roles (`Sec[0]..Sec[9]`)

- `Sec[0]` (`+0x08`): On-screen elements in bottom-to-top Z-order. Each `16B` payload is `<IhhII`: `(targetId, x, y, 0, 0)`.
- `Sec[1]` (`+0x10`): Unused (`count = 0`).
- `Sec[2]` (`+0x18`): Single images (`id = 0x02000000 | idx`).
- `Sec[3]` (`+0x20`): Image lists (`id = 0x03000000 | idx`).
- `Sec[4]` (`+0x28`): Frame animations (`id = 0x04000000 | idx`).
- `Sec[5]` (`+0x30`): Embedded Lua scripts and script PNG assets (`id = 0x05000000 | idx`).
- `Sec[6]` (`+0x38`): Reserved (`count = 0`).
- `Sec[7]` (`+0x40`): Native widget properties (`id = 0x07000000 | idx`).
- `Sec[8]` (`+0x48`): Native gear-menu style/complication option table (`id = 0x08000000 | idx`).
- `Sec[9]` (`+0x50`): Native tap-zone / app launch actions (`id = 0x09000000 | idx`).

Each section table row is 16 bytes:

```text
struct SectionRow {
    u32 element_id;
    u32 reserved;       // 0
    u32 payload_offset;
    u32 payload_size;
}
```

Empty sections set `count = 0` and keep `tableOffset` equal to the running cursor so offsets remain monotonic. All payload blocks are padded to 4-byte alignment.

---

## 4. `Sec[5]` Script & Asset Entries

Each `Sec[5]` payload stores one file (`lua/main.lua`, `lua/bg.png`, etc.):

```text
u32  packed_lens   = (len(name_ascii) << 24) | len(data)
u8   reserved[16]  = 0x00 * 16
u8   name_ascii[]  // e.g. "lua/main.lua" (not NUL-terminated)
u8   data[]
u8   pad4[]        // align to 4-byte boundary
```

When packing multiple styles (`faceCount > 1`), identical `Sec[5]` file payloads and `Sec[2]` image payloads are written **once** and referenced by offset from every `Face[i]` table, keeping multi-style binaries compact.

---

## 5. Native `Sec[9]` Tap Actions (`56` bytes) & Smart Band 10/11 Bit `0x10`

To open built-in firmware apps from a Lua watchface:

1. Place the Lua container (`0x05000000 | idx`) first in `Sec[0]`, followed by `Sec[9]` tap zones (`0x09000000 | tap_idx`) on top.
2. In Lua, clear `lvgl.FLAG.CLICKABLE` and set `lvgl.FLAG.EVENT_BUBBLE` on `root` and child widgets so touch events pass through to the native `Sec[9]` layer.

Each `Sec[9]` payload is 56 bytes:

| Offset | Size | Field |
| --- | --- | --- |
| `0x00` | `40B` | ASCII action name, NUL-padded |
| `0x28` | `8B` | Native target application code |
| `0x30` | `4B` | `u32 image_id` (`0x02000000 | idx`, transparent hit-area sprite in `Sec[2]`) |
| `0x34` | `2B` | `u16 width` |
| `0x36` | `2B` | `u16 height` |

### Critical Smart Band 10/11 Byte `[3]` Flag (`0x10`)

Many legacy watchface generators write `0x00` in byte `[3]` (offset `0x2B`) of the 8-byte app code, which silently prevents tap targets from launching apps on Smart Band 10/11 firmware. Byte `[3]` must have bit `0x10` set:

| Target App | 8-Byte Dispatch Code (`hex`) |
| --- | --- |
| Heart Rate | `01 00 53 10 00 00 00 00` |
| SpO2 | `01 00 e3 10 00 00 00 00` |
| Steps / Calories / Activity | `01 00 33 11 00 00 00 00` |
| Stress | `01 00 43 10 00 00 00 00` |
| Sleep | `01 00 c3 10 00 00 00 00` |
| Battery | `01 00 a3 11 00 00 00 00` |
| Weather | `01 00 13 12 00 00 00 00` |
| Timer | `01 00 63 12 00 00 00 00` |
| Alarm | `01 00 83 12 00 00 00 00` |
| Vitality | `01 00 63 13 00 00 00 00` |
| Calendar | `01 00 53 14 00 00 00 00` |

---

## 6. `0x00000406` RGB565+Alpha RLE Image Format

Both `Sec[2]` images and the trailing watchface preview use this block layout:

1. Convert each RGBA pixel into 3 bytes `(rgb565_lo, rgb565_hi, alpha)`. When `alpha == 0`, zero out `(r, g, b)`.
2. Prepend the 8-byte stream header:
   `b"\xe0\x21\xa5\x5a" + struct.pack("<I", ((width * height * 3) << 4) | 3)`
3. Encode pixel stream runs:
   - `ctrl` in `1..127` (`< 0x80`): repeat the next 3-byte pixel `ctrl` times.
   - `0x80 | len` (`len` in `1..127`): copy the next `len` raw 3-byte pixels.
4. Prepend the 12-byte image block header:
   `struct.pack("<III", 0x00000406, width | (height << 16), len(rle_stream))`
