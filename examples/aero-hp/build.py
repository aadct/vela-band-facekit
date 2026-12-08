#!/usr/bin/env python3
"""Build Aero HP Band 11 (.bin, .face, project .zip, and optional HTML renders)."""

from __future__ import annotations

import argparse
import functools
import http.server
import os
import re
import shutil
import socketserver
import subprocess
import sys
import threading
import zipfile
from pathlib import Path
from PIL import Image

EXAMPLE_DIR = Path(__file__).resolve().parent
REPO_ROOT = EXAMPLE_DIR.parent.parent
for _p in (EXAMPLE_DIR, REPO_ROOT):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))

from facekit.packer import pack_multistyle_watchface, tap_zones_for_style, verify_watchface_binary
from facekit.rle import encode_rle_image, verify_rle_image
from gen_extra_sprites import generate_all as generate_extra_sprites

FACE_ID = "167288411"
FACE_TITLE = "Aero HP Band 11"

STYLES: list[tuple[str, tuple[str, str, str]]] = [
    ("main.lua", ("hr", "spo2", "steps")),       # Default: HR + SpO2 + Steps
    ("s1.lua",   ("hr", "steps", "calories")),  # HR + Steps + Calories
    ("s2.lua",   ("hr", "calories", "spo2")),   # HR + Calories + SpO2
    ("s3.lua",   ("steps", "calories", "spo2")),# Steps + Calories + SpO2
    ("s4.lua",   ("hr", "stress", "steps")),    # HR + Stress + Steps
]

SPRITES = {
    "bg_212x520.png": (0, 0, 212, 520),
    "card_time.png": (230, 0, 188, 114),
    "card_hp.png": (230, 124, 188, 146),
    "pill_bat.png": (230, 280, 84, 22),
    "pill_date.png": (324, 280, 124, 24),
    "pill_sec.png": (460, 280, 54, 27),
    "orb_hp_green.png": (230, 320, 46, 46),
    "orb_hp_amber.png": (286, 320, 46, 46),
    "orb_hp_red.png": (342, 320, 46, 46),
    "badge_ok.png": (230, 380, 58, 22),
    "badge_warn.png": (298, 380, 58, 22),
    "badge_crit.png": (366, 380, 58, 22),
    "pill_hr.png": (230, 415, 90, 42),
    "pill_spo2.png": (330, 415, 90, 42),
    "pill_steps.png": (230, 470, 146, 40),
    "hp_bar_overlay.png": (230, 525, 164, 22),
    "sec_bar_overlay.png": (230, 560, 104, 12),
}


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


def make_style_launcher(slots: tuple[str, str, str]) -> bytes:
    src = (
        f'-- Auto-generated style preset: {slots[0]} / {slots[1]} / {slots[2]}\n'
        'local dir = SCRIPT_PATH or ""\n'
        'local ok, runCore = pcall(dofile, dir .. "aero_core.lua")\n'
        'if not ok or type(runCore) ~= "function" then\n'
        '    if package and type(package.path) == "string" then\n'
        '        package.path = dir .. "?.lua;" .. package.path\n'
        '    end\n'
        '    package.loaded["aero_core"] = nil\n'
        '    runCore = require("aero_core")\n'
        'end\n'
        f'runCore({{ "{slots[0]}", "{slots[1]}", "{slots[2]}" }})\n'
    )
    return src.encode("utf-8")


def build_fprj_xml(title: str, lua_name: str, slots: tuple[str, str, str]) -> bytes:
    lines = [
        '<?xml version="1.0" encoding="utf-16"?>',
        '<FaceProject DeviceType="466">',
        f'  <Screen Title="{title}" Bitmap="preview.png">',
        f'    <Widget p3:type="FaceWidgetContainer" Shape="34" Name="app_lua%2F{lua_name}" X="0" Y="0" Width="212" Height="520" Alpha="0" Visible_Src="0" xmlns:p3="http://www.w3.org/2001/XMLSchema-instance" />',
    ]
    for _, app_key, x, y, w, h in tap_zones_for_style(slots):
        lines.append(
            f'    <Widget p3:type="FaceWidgetImage" Shape="30" Name="btn_[{app_key}]_RGBA" Bitmap="tap_{w}x{h}.png" X="{x}" Y="{y}" Width="{w}" Height="{h}" Alpha="0" Visible_Src="0" xmlns:p3="http://www.w3.org/2001/XMLSchema-instance" />'
        )
    lines.append('  </Screen>')
    lines.append('</FaceProject>')
    return ("\n".join(lines) + "\n").encode("utf-16")


def render_html_assets(chrome_bin: str) -> None:
    assets_dir = EXAMPLE_DIR / "assets"
    assets_dir.mkdir(parents=True, exist_ok=True)
    handler = functools.partial(QuietHandler, directory=str(EXAMPLE_DIR))
    with socketserver.TCPServer(("127.0.0.1", 0), handler) as httpd:
        port = httpd.server_address[1]
        threading.Thread(target=httpd.serve_forever, daemon=True).start()

        def snap(url_path: str, out_png: Path, w: int, h: int) -> None:
            subprocess.run([
                chrome_bin, "--headless=new", "--no-sandbox", "--disable-gpu",
                "--hide-scrollbars", "--force-device-scale-factor=1",
                "--default-background-color=00000000",
                f"--window-size={w},{h}",
                f"--screenshot={out_png}",
                f"http://127.0.0.1:{port}/{url_path}",
            ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        sheet_tmp = EXAMPLE_DIR / "_sheet_tmp.png"
        snap("watchface.html", EXAMPLE_DIR / "preview.png", 212, 520)
        snap("showcase.html", EXAMPLE_DIR / "showcase.png", 960, 1160)
        snap("asset_sheet.html", sheet_tmp, 600, 760)
        httpd.shutdown()

    sheet = Image.open(sheet_tmp)
    for name, (x, y, w, h) in SPRITES.items():
        sheet.crop((x, y, x + w, y + h)).save(assets_dir / name)
    sheet_tmp.unlink(missing_ok=True)
    generate_extra_sprites(assets_dir)


def build_package(out_dir: Path, face_id: str = FACE_ID, title: str = FACE_TITLE, render: bool = False) -> dict:
    if render:
        chrome = shutil.which("google-chrome") or shutil.which("chromium") or shutil.which("chromium-browser")
        if not chrome:
            raise RuntimeError("No Chrome/Chromium binary found for --render")
        render_html_assets(chrome)

    assets_dir = EXAMPLE_DIR / "assets"
    core_bytes = (EXAMPLE_DIR / "aero_core.lua").read_bytes()
    main_bytes = (EXAMPLE_DIR / "main.lua").read_bytes()

    refs = sorted(set(re.findall(r'asset\("([^"]+)"\)', core_bytes.decode("utf-8"))))
    if not refs:
        raise RuntimeError("No asset(...) references found in aero_core.lua")

    files: list[tuple[str, bytes]] = []
    for name in refs:
        p = assets_dir / name
        if not p.exists():
            raise FileNotFoundError(f"Missing asset file: {p}")
        files.append((f"lua/{name}", p.read_bytes()))
    files.append(("lua/aero_core.lua", core_bytes))
    files.append(("lua/main.lua", main_bytes))
    for lua_name, slots in STYLES[1:]:
        files.append((f"lua/{lua_name}", make_style_launcher(slots)))

    preview_im = Image.open(EXAMPLE_DIR / "preview.png").convert("RGBA").resize((212, 520), Image.Resampling.LANCZOS)
    tail = encode_rle_image(preview_im)
    verify_rle_image(tail, 212, 520)

    blob = pack_multistyle_watchface(face_id, title, files, STYLES, tail)
    info = verify_watchface_binary(blob, expected_styles=STYLES, check_lua=True)

    out_dir.mkdir(parents=True, exist_ok=True)
    out_bin = out_dir / "aero_hp_band11.bin"
    out_face = out_dir / "aero_hp_band11.face"
    out_zip = out_dir / "aero_hp_band11_project.zip"
    fprj_path = out_dir / "aero_hp_band11.fprj"

    out_bin.write_bytes(blob)
    out_face.write_bytes(blob)
    fprj_bytes = build_fprj_xml(title, STYLES[0][0], STYLES[0][1])
    fprj_path.write_bytes(fprj_bytes)

    with zipfile.ZipFile(out_zip, "w", zipfile.ZIP_DEFLATED) as zf:
        for fname in ("main.lua", "aero_core.lua", "preview.png", "watchface.html", "showcase.html"):
            zf.write(EXAMPLE_DIR / fname, arcname=fname)
        zf.writestr("aero_hp_band11.fprj", fprj_bytes)
        for fi, (lua_name, slots) in enumerate(STYLES[1:], 1):
            zf.writestr(f"face_{fi}.fprj", build_fprj_xml(f"{title} #{fi+1}", lua_name, slots))
            zf.writestr(f"app/lua/{lua_name}", make_style_launcher(slots))
        zf.writestr("app/lua/main.lua", main_bytes)
        zf.writestr("app/lua/aero_core.lua", core_bytes)
        for sname in refs:
            sp = assets_dir / sname
            zf.write(sp, arcname=f"assets/{sname}")
            zf.write(sp, arcname=f"app/lua/{sname}")
        zf.write(out_bin, arcname="aero_hp_band11.bin")
        zf.write(out_face, arcname="aero_hp_band11.face")

    return {
        **info,
        "out_bin": str(out_bin),
        "out_face": str(out_face),
        "out_zip": str(out_zip),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Build Aero HP Band 11 binaries and project bundle.")
    parser.add_argument("--out", type=Path, default=EXAMPLE_DIR / "dist", help="Output directory")
    parser.add_argument("--id", default=FACE_ID, help="Unique watchface ID string")
    parser.add_argument("--title", default=FACE_TITLE, help="Watchface display title")
    parser.add_argument("--render", action="store_true", help="Re-render sprites & previews via headless Chrome")
    args = parser.parse_args()

    res = build_package(args.out, face_id=args.id, title=args.title, render=args.render)
    print(
        f"Packed {res['face_count']} styles, {len(res['lua_files'])} Lua scripts -> "
        f"{res['size_bytes']} bytes ({res['out_bin']}, {res['out_face']}, {res['out_zip']})"
    )


if __name__ == "__main__":
    main()
