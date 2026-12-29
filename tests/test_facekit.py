"""Automated tests for vela-band-facekit compiler, RLE codec, Lua checker, and Aero HP build."""

from __future__ import annotations

import importlib.util
from pathlib import Path
from PIL import Image

from facekit.packer import (
    APP_CODES,
    pack_multistyle_watchface,
    validate_lua_syntax_balance,
    verify_watchface_binary,
)
from facekit.rle import decode_rle_image, encode_rle_image, verify_rle_image

REPO_ROOT = Path(__file__).resolve().parent.parent
AERO_DIR = REPO_ROOT / "examples" / "aero-hp"


def test_rle_roundtrip_mixed_runs() -> None:
    im = Image.new("RGBA", (16, 12), (0, 0, 0, 0))
    for x in range(16):
        im.putpixel((x, 3), (255, 128, 64, 255))
        im.putpixel((x, 4), (x * 16, 200, 32, 200))
    blk = encode_rle_image(im)
    w, h = verify_rle_image(blk, 16, 12)
    assert (w, h) == (16, 12)
    dw, dh, raw = decode_rle_image(blk)
    assert (dw, dh) == (16, 12)
    assert len(raw) == 16 * 12 * 3
    # Transparent pixel at (0, 0) must zero out RGB565 and alpha
    assert raw[0:3] == b"\x00\x00\x00"


def test_app_codes_have_band10_11_bit() -> None:
    for key, code in APP_CODES.items():
        assert len(code) == 8, key
        assert code[3] & 0x10 == 0x10, f"{key} missing bit 0x10 in byte[3]"


def test_lua_balance_checker() -> None:
    valid = """
    -- function unclosed comment [ {
    local s = "if then end ] }"
    local obj = { ["end"] = true }
    local function test(a)
        if a > 0 then
            repeat
                a = a - 1
            until a == 0
        end
    end
    """
    assert validate_lua_syntax_balance(valid, "valid.lua") == []

    broken = "local function f()\n  if true then\n    print(1)\nend\n"
    errs = validate_lua_syntax_balance(broken, "broken.lua")
    assert errs


def test_pack_and_verify_synthetic_multistyle() -> None:
    styles = [
        ("main.lua", ("hr", "spo2", "steps")),
        ("s1.lua", ("hr", "steps", "calories")),
    ]
    files = [
        ("lua/main.lua", b"local x = 1\n"),
        ("lua/s1.lua", b"local x = 2\n"),
    ]
    preview = encode_rle_image(Image.new("RGBA", (32, 64), (10, 80, 160, 255)))
    blob = pack_multistyle_watchface("999001", "Test Face", files, styles, preview)
    info = verify_watchface_binary(blob, expected_styles=styles, check_lua=True)
    assert info["face_id"] == "999001"
    assert info["title"] == "Test Face"
    assert info["face_count"] == 2
    assert info["setup_flags"] == 0x02
    assert info["preview_size"] == (32, 64)
    assert info["tap_records"] == 10


def test_aero_hp_build_end_to_end(tmp_path: Path) -> None:
    spec = importlib.util.spec_from_file_location("aero_build", AERO_DIR / "build.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    res = mod.build_package(tmp_path, render=False)
    assert res["face_count"] == 5
    assert res["setup_flags"] == 0x02
    assert res["preview_size"] == (212, 520)
    assert res["tap_records"] == 25
    assert Path(res["out_bin"]).read_bytes() == Path(res["out_face"]).read_bytes()
    assert Path(res["out_zip"]).exists()


def test_aero_assets_have_clean_corners() -> None:
    assets_dir = AERO_DIR / "assets"
    for p in sorted(assets_dir.glob("*.png")):
        im = Image.open(p).convert("RGBA")
        w, h = im.size
        corners = [
            im.getpixel((0, 0))[3],
            im.getpixel((w - 1, 0))[3],
            im.getpixel((0, h - 1))[3],
            im.getpixel((w - 1, h - 1))[3],
        ]
        assert corners == [0, 0, 0, 0], f"{p.name} has non-zero corner alpha: {corners}"
    core = (AERO_DIR / "aero_core.lua").read_text("utf-8")
    assert "0x07438d" not in core, "Unrounded blue root background would bleed in Style/carousel preview"
