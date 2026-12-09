from std.testing import TestSuite, assert_equal, assert_true
from std.collections import List, Optional

from surrealdb.cbor import CborCodec
from surrealdb.types import RpcRequest


def test_encode_rpc_request_minimal() raises:
    var codec = CborCodec()
    var req = RpcRequest(id="1", method="version")
    var bytes = codec.encode_rpc_request(req)

    # map(2) => 0xA2
    assert_true(len(bytes) > 0)
    assert_equal(bytes[0], UInt8(0xA2))


def test_encode_rpc_request_with_params_session_txn() raises:
    var codec = CborCodec()
    var params = List[List[UInt8]]()
    params.append(codec.encode_text("SELECT 1"))
    params.append(codec.encode_text("{}"))

    var req = RpcRequest(
        id="7",
        method="query",
        params=params^,
        session=Optional("session-1"),
        txn=Optional("txn-1"),
    )

    var bytes = codec.encode_rpc_request(req)

    # map(5) => 0xA5
    assert_true(len(bytes) > 0)
    assert_equal(bytes[0], UInt8(0xA5))


def test_encode_text_helper() raises:
    var codec = CborCodec()
    var encoded = codec.encode_text("hi")
    # CBOR text string of length 2: 0x62 0x68 0x69
    assert_equal(len(encoded), 3)
    assert_equal(encoded[0], UInt8(0x62))
    assert_equal(encoded[1], UInt8(0x68))
    assert_equal(encoded[2], UInt8(0x69))


def test_encode_int_helper() raises:
    var codec = CborCodec()
    # CBOR positive int 42 > 23 uses the 1-byte extended form: 0x18 0x2A
    var pos = codec.encode_int(42)
    assert_equal(len(pos), 2)
    assert_equal(pos[0], UInt8(0x18))
    assert_equal(pos[1], UInt8(42))

    # Small positive int 5 fits in the type byte: major type 0, ai=5 => 0x05
    var small = codec.encode_int(5)
    assert_equal(len(small), 1)
    assert_equal(small[0], UInt8(0x05))

    var neg = codec.encode_int(-1)
    # CBOR negative int -1 = major type 1 with value 0 => 0x20
    assert_equal(len(neg), 1)
    assert_equal(neg[0], UInt8(0x20))


def test_encode_bool_helper() raises:
    var codec = CborCodec()
    var t = codec.encode_bool(True)
    assert_equal(t[0], UInt8(0xF5))
    var f = codec.encode_bool(False)
    assert_equal(f[0], UInt8(0xF4))


def test_encode_null_helper() raises:
    var codec = CborCodec()
    var n = codec.encode_null()
    assert_equal(n[0], UInt8(0xF6))


def test_decode_renders_record_id_as_table_colon_id() raises:
    """SurrealDB's tag(8, ["car", "a"]) should render as `car:a`, not the raw tag form."""
    var codec = CborCodec()
    var payload = List[UInt8]()
    payload.append(UInt8(0xC8))  # tag 8 (RECORD_ID)
    payload.append(UInt8(0x82))  # array of 2
    payload.append(UInt8(0x63))  # text(3)
    payload.append(UInt8(0x63))  # 'c'
    payload.append(UInt8(0x61))  # 'a'
    payload.append(UInt8(0x72))  # 'r'
    payload.append(UInt8(0x61))  # text(1)
    payload.append(UInt8(0x61))  # 'a'
    var s = codec.decode_value_to_string(payload)
    assert_equal(s, "car:a")


def test_decode_renders_none_tag_as_keyword() raises:
    """SurrealDB's tag(6, null) is the NONE marker; render it as NONE."""
    var codec = CborCodec()
    var payload = List[UInt8]()
    payload.append(UInt8(0xC6))  # tag 6 (NONE)
    payload.append(UInt8(0xF6))  # null
    assert_equal(codec.decode_value_to_string(payload), "NONE")


def test_decode_renders_uuid_tag_as_inner_string() raises:
    """SurrealDB's tag(9, "deadbeef") should render as just the inner string."""
    var codec = CborCodec()
    var payload = List[UInt8]()
    payload.append(UInt8(0xC9))  # tag 9 (UUID_STRING)
    payload.append(UInt8(0x68))  # text(8)
    payload.append(UInt8(0x64))  # 'd'
    payload.append(UInt8(0x65))  # 'e'
    payload.append(UInt8(0x61))  # 'a'
    payload.append(UInt8(0x64))  # 'd'
    payload.append(UInt8(0x62))  # 'b'
    payload.append(UInt8(0x65))  # 'e'
    payload.append(UInt8(0x65))  # 'e'
    payload.append(UInt8(0x66))  # 'f'
    var s = codec.decode_value_to_string(payload)
    assert_equal(s, '"deadbeef"')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
