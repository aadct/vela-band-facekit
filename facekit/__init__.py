"""Clean-room watchface compiler and verifier for the 0x1234A55A VelaOS binary format."""

from .packer import (
    APP_CODES,
    PACK_MAGIC,
    pack_multistyle_watchface,
    tap_zones_for_style,
    validate_lua_syntax_balance,
    verify_watchface_binary,
)
from .rle import decode_rle_image, encode_rle_image, verify_rle_image

__all__ = [
    "APP_CODES",
    "PACK_MAGIC",
    "decode_rle_image",
    "encode_rle_image",
    "pack_multistyle_watchface",
    "tap_zones_for_style",
    "validate_lua_syntax_balance",
    "verify_rle_image",
    "verify_watchface_binary",
]
