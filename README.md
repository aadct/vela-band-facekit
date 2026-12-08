# vela-band-facekit

Unofficial clean-room watchface compiler, `5A A5 34 12` binary format specification, and **Aero HP** watchface **for Xiaomi Smart Band 9 / 10 / 11** (VelaOS).

<p align="center">
  <img src="docs/images/showcase.png" alt="Aero HP Smart Band 11 Showcase" width="520" />
</p>

## Why This Exists

Existing community watchface builders often rely on closed Windows binaries or emit legacy `Sec[9]` action headers that silently break native app tap zones on **Smart Band 10 / 11** firmware.

`vela-band-facekit` provides:
- **Pure-Python cross-platform compiler (`facekit`):** Builds `.bin` and `.face` watchface binaries directly from Lua scripts and PNG assets on Linux/macOS/Windows (`struct` + `Pillow` only).
- **Band 10/11 `Sec[9]` tap-zone fix:** Emits verified 56-byte native tap action codes with byte `[3]` bit `0x10` set so heart rate, SpO2, steps, sleep, calories, stress, and calendar open natively from inside an interactive Lua watchface.
- **Multi-style packing (`0x1E |= 0x02`):** Enables the native gear-menu style switcher while deduplicating shared `Sec[5]` Lua/PNG payloads and `Sec[2]` transparent tap sprites.
- **Strict roundtrip binary & Lua verifier (`vela-facekit verify`):** Validates headers, section offset tables, `0x00000406` RGB565+Alpha RLE streams, tap targets, and Lua delimiter/block balance before flashing to hardware.
- **Aero HP Band 11 (`examples/aero-hp/`):** A complete Frutiger Aero watchface featuring live seconds, smoothstep HP readiness model (sleep, activity, standing, HR, stress, SpO2, recovery), 5 switchable bottom sensor presets, and automated headless-Chrome sprite slicing.

---

## Quick Start

### 1. Install & Run Tests

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -e ".[dev]"
pytest
```

### 2. Build Aero HP Watchface (`.bin`, `.face`, `_project.zip`)

```bash
python3 examples/aero-hp/build.py --out examples/aero-hp/dist
```

Pass `--render` if Google Chrome / Chromium is installed and you want to re-render the HTML sprite sheet and showcase previews from scratch:

```bash
python3 examples/aero-hp/build.py --render --out examples/aero-hp/dist
```

### 3. Verify Any Packed `.bin` or `.face`

```bash
vela-facekit verify examples/aero-hp/dist/aero_hp_band11.bin
```

---

## Documentation

- [`docs/FORMAT_5AA53412.md`](docs/FORMAT_5AA53412.md) — Clean-room specification of the `5A A5 34 12` header, `FaceHeader`, `Sec[0]..Sec[9]`, `Sec[5]` files, `Sec[9]` bit `0x10` tap actions, and `0x00000406` RLE encoding.
- [`docs/VELA_LUA_DATAMAN.md`](docs/VELA_LUA_DATAMAN.md) — VelaOS LVGL Lua lifecycle, `dataman` fixed-point `// 256` & `0x7FFF0000` guard, verified keys (`healthPressureIndex`, sleep quirks), and background power optimization.

---

## Repository Layout

```text
vela-band-facekit/
├── facekit/                 # Pure-Python compiler, RLE codec, Lua checker, CLI
├── docs/
│   ├── FORMAT_5AA53412.md   # Binary container & RLE specification
│   ├── VELA_LUA_DATAMAN.md  # VelaOS Lua + dataman programming guide
│   └── images/              # Watchface preview & showcase renders
├── examples/aero-hp/        # Aero HP watchface (Lua, HTML sprite sheet, builder)
└── tests/                   # Automated pytest suite
```

---

## Legal & Trademark Notice

- This is an **unofficial** open-source toolset and watchface **for** Xiaomi Smart Band 9/10/11, created independently for clean-room interoperability. It is not affiliated with, endorsed by, or sponsored by Xiaomi Inc.
- No proprietary vendor tools, decompiled binaries, or licensed fonts are included in this repository. HTML previews use standard system/open sans-serif fonts; on-device Lua references the watch firmware's built-in font API at runtime.
- Licensed under the [MIT License](LICENSE).
