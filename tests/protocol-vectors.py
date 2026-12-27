#!/usr/bin/env python3
"""Golden-byte checks for the packet framing shared by relay and Swift codec.

This does not compile Swift; it pins the expected wire format and verifies the
Swift source contains the same magic values and field order.
"""

from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parents[1]
codec = (ROOT / "SaperePotere/ProtocolCodec.swift").read_text()


def i32(value: int) -> bytes:
    return struct.pack("<i", value)


# Connection request / ACK: magic, signed ID, 32 zero bytes.
assert bytes([0x8A, 0x33]) + i32(-1) + bytes(32) == bytes.fromhex(
    "8a33ffffffff" + "00" * 32
)

# UID packet: 7-byte magic, 0x63, little-endian length, UTF-8 UID.
uid = b"0123456789abcdef"
uid_packet = bytes([0x0C, 0x89, 0xE8, 0x84, 0x61, 0x03, 0xF4, 0x63]) + i32(len(uid)) + uid
assert uid_packet.hex() == "0c89e8846103f4631000000030313233343536373839616263646566"

# Data packet header: magic, message ID, total, index, part length, offset.
body = bytes([0x33, 0x29]) + i32(-7503) + i32(2) + b"{}"
packet = bytes([0xAE, 0x7F]) + i32(7) + i32(1) + i32(0) + i32(len(body)) + i32(0) + body
assert packet[:22].hex() == "ae7f0700000001000000000000000c00000000000000"
assert packet[22:].hex() == "3329b1e2ffff020000007b7d"

# Fragmentation boundary used by both implementations.
fragment_size = 1002
assert (fragment_size + fragment_size - 1) // fragment_size == 1
assert (fragment_size + 1 + fragment_size - 1) // fragment_size == 2

for token in (
    "0xae, 0x7f", "0xc1, 0x48", "0x33, 0x29", "0xa3, 0xd3",
    "0x0c, 0x89, 0xe8, 0x84, 0x61, 0x03, 0xf4",
    "0xaf, 0xe4, 0x87, 0x3d, 0x82, 0xed, 0x6c",
    "0x8a, 0x33", "appendInt32LE(messageID)", "appendInt32LE(Int32(total))",
    "appendInt32LE(Int32(index))", "appendInt32LE(Int32(part.count))",
    "appendInt32LE(Int32(offset))",
):
    assert token in codec, f"Swift codec missing {token}"

print("protocol vectors: OK")
