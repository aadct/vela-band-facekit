"""CLI entry point for vela-band-facekit."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from .packer import verify_watchface_binary


def cmd_verify(path: Path) -> int:
    data = path.read_bytes()
    info = verify_watchface_binary(data, check_lua=True)
    print(json.dumps(info, ensure_ascii=False, indent=2))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="vela-facekit",
        description="Clean-room compiler and validator for 5A A5 34 12 Smart Band watchfaces.",
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_verify = sub.add_parser("verify", help="Validate binary header, RLE blocks, Sec[9] taps, and Lua balance")
    p_verify.add_argument("file", type=Path, help="Path to .bin or .face file")

    args = parser.parse_args(argv)
    if args.cmd == "verify":
        return cmd_verify(args.file)
    return 1


if __name__ == "__main__":
    sys.exit(main())
