from std.testing import TestSuite, assert_equal, assert_true, assert_raises

from surrealdb.cbor import CborCodec, CborValueDecoder, DecodedValue
from surrealdb.value import RecordId, Uuid


def test_decode_null() raises:
    var decoder = CborValueDecoder()
    var payload = List[UInt8]()
    payload.append(UInt8(0xF6))
    var v = decoder.decode(payload)
    assert_equal(v.kind, "null")


def test_decode_bool_true() raises:
    var decoder = CborValueDecoder()
    var payload = List[UInt8]()
    payload.append(UInt8(0xF5))
    var v = decoder.decode(payload)
    assert_equal(v.kind, "bool")
    assert_true(v.bool_val)


def test_decode_bool_false() raises:
    var decoder = CborValueDecoder()
    var payload = List[UInt8]()
    payload.append(UInt8(0xF4))
    var v = decoder.decode(payload)
    assert_equal(v.kind, "bool")
    assert_true(not v.bool_val)


def test_decode_int() raises:
    var decoder = CborValueDecoder()
    var codec = CborCodec()
    var payload = codec.encode_int(42)
    var v = decoder.decode(payload)
    assert_equal(v.kind, "int")
    assert_equal(v.int_val, 42)


def test_decode_negative_int() raises:
    var decoder = CborValueDecoder()
    var codec = CborCodec()
    var payload = codec.encode_int(-10)
    var v = decoder.decode(payload)
    assert_equal(v.kind, "int")
    assert_equal(v.int_val, -10)


def test_decode_text() raises:
    var decoder = CborValueDecoder()
    var codec = CborCodec()
    var payload = codec.encode_text("hello")
    var v = decoder.decode(payload)
    assert_equal(v.kind, "text")
    assert_equal(v.text_val, "hello")


def test_decode_array() raises:
    var decoder = CborValueDecoder()
    var codec = CborCodec()
    var items = List[List[UInt8]]()
    items.append(codec.encode_int(1))
    items.append(codec.encode_int(2))
    var payload = codec.encode_array(items)
    var v = decoder.decode(payload)
    assert_equal(v.kind, "array")
    assert_equal(len(v.array_items), 2)
    assert_equal(v.array_items[0].int_val, 1)
    assert_equal(v.array_items[1].int_val, 2)


def test_decode_tagged() raises:
    var decoder = CborValueDecoder()
    # Build tag(37, text("test")) : tag 37 needs 0xD8 0x25
    var payload = List[UInt8]()
    payload.append(UInt8(0xD8))
    payload.append(UInt8(37))
    # text "test" = 0x64 0x74 0x65 0x73 0x74
    payload.append(UInt8(0x64))
    payload.append(UInt8(0x74))
    payload.append(UInt8(0x65))
    payload.append(UInt8(0x73))
    payload.append(UInt8(0x74))
    var v = decoder.decode(payload)
    assert_equal(v.kind, "tagged")
    assert_equal(v.tag_num, 37)
    assert_true(len(v.tagged_items) == 1)
    assert_equal(v.tagged_items[0].kind, "text")
    assert_equal(v.tagged_items[0].text_val, "test")


def test_decoded_value_to_string_null() raises:
    var v = DecodedValue.null()
    assert_equal(v.to_string(), "null")


def test_decoded_value_to_string_int() raises:
    var v = DecodedValue.integer(99)
    assert_equal(v.to_string(), "99")


def test_decoded_value_to_string_text() raises:
    var v = DecodedValue.text("hello")
    assert_equal(v.to_string(), '"hello"')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
