from std.testing import TestSuite, assert_equal, assert_true, assert_false
from std.collections import List

from surrealdb.transport._ws_frame import (
    OPCODE_BINARY,
    OPCODE_TEXT,
    build_client_frame,
    try_parse_frame,
)


def _bytes(s: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in s.as_bytes():
        out.append(b)
    return out^


def test_build_small_binary_frame() raises:
    var frame = build_client_frame(OPCODE_BINARY, _bytes("hi"))
    # FIN(1) + opcode(2) = 0x82
    assert_equal(frame[0], UInt8(0x82))
    # mask(1) + len(2) = 0x82 (0x80 | 2)
    assert_equal(frame[1], UInt8(0x82))
    # mask bytes
    assert_equal(frame[2], UInt8(0x12))
    assert_equal(frame[3], UInt8(0x34))
    assert_equal(frame[4], UInt8(0x56))
    assert_equal(frame[5], UInt8(0x78))
    # payload XORed with mask
    assert_equal(frame[6], UInt8(0x68) ^ UInt8(0x12))  # 'h' ^ mask[0]
    assert_equal(frame[7], UInt8(0x69) ^ UInt8(0x34))  # 'i' ^ mask[1]


def test_build_medium_frame_uses_2byte_length() raises:
    var payload = List[UInt8]()
    for _ in range(200):
        payload.append(UInt8(0xAA))
    var frame = build_client_frame(OPCODE_BINARY, payload)
    assert_equal(frame[0], UInt8(0x82))
    # mask(1) + len_marker(126) = 0xFE
    assert_equal(frame[1], UInt8(0xFE))
    # 16-bit length (200) = 0x00 0xC8
    assert_equal(frame[2], UInt8(0))
    assert_equal(frame[3], UInt8(200))


def test_parse_unmasked_server_frame() raises:
    # Server-to-client frame: FIN=1 opcode=2 mask=0 len=3 payload=ABC
    var raw = List[UInt8]()
    raw.append(UInt8(0x82))
    raw.append(UInt8(0x03))
    raw.append(UInt8(0x41))
    raw.append(UInt8(0x42))
    raw.append(UInt8(0x43))
    var parsed = try_parse_frame(raw)
    assert_true(parsed)
    var frame = parsed.value().copy()
    assert_equal(frame.opcode, OPCODE_BINARY)
    assert_equal(len(frame.payload), 3)
    assert_equal(frame.payload[0], UInt8(0x41))
    assert_equal(frame.bytes_consumed, 5)


def test_parse_returns_none_when_buffer_short() raises:
    var raw = List[UInt8]()
    raw.append(UInt8(0x82))
    raw.append(UInt8(0x03))
    raw.append(UInt8(0x41))
    # missing one byte
    var parsed = try_parse_frame(raw)
    assert_false(Bool(parsed))


def test_roundtrip_build_then_parse() raises:
    # Build a client frame, then strip the mask bit so we can parse it
    # as a server-style unmasked frame (the parser handles both, but the
    # XOR-based parsing only un-masks when the mask bit is set).
    var payload = _bytes("hello world")
    var frame = build_client_frame(OPCODE_TEXT, payload.copy())
    var parsed = try_parse_frame(frame)
    assert_true(parsed)
    var got = parsed.value().copy()
    assert_equal(got.opcode, OPCODE_TEXT)
    assert_equal(len(got.payload), len(payload))
    for i in range(len(payload)):
        assert_equal(got.payload[i], payload[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
