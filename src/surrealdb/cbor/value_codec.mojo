# CBOR <-> `SurrealValue`, the SDK's real wire codec.
#
# Tag numbers come from `tags.mojo` and match `@surrealdb/sqon`'s table
# byte for byte. Several types have a *decode* form and an *encode* form that
# differ, because the server accepts both spellings but the SDKs agree on one
# when writing:
#
#   datetime  decode tag 0 (RFC 3339 text) or 12 ([secs, nanos]) -> encode 12
#   duration  decode tag 13 (text) or 14 ([secs, nanos])         -> encode 14
#   uuid      decode tag 9 (text) or 37 (16 raw bytes)           -> encode 37
#
# Anything untagged maps to the natural CBOR type: byte strings become BYTES,
# maps become OBJECT, arrays become ARRAY.

from std.collections import List, Optional
from std.memory import bitcast

from .tags import CborTags
from ..errors import fail_decode
from ..value.value import SurrealValue, ValueKind


struct CborHead(Copyable, Movable, ImplicitlyCopyable):
    """The decoded initial byte(s) of a CBOR item.

    Replaces the `Tuple[Int, Int, Int, Int]` the old decoder returned and
    indexed positionally as `head[0]` / `head[3]`.
    """

    var major: Int
    var info: Int
    var value: Int
    var payload_at: Int
    var ok: Bool
    var indefinite: Bool

    def __init__(
        out self,
        major: Int = -1,
        info: Int = -1,
        value: Int = 0,
        payload_at: Int = 0,
        ok: Bool = False,
        indefinite: Bool = False,
    ):
        self.major = major
        self.info = info
        self.value = value
        self.payload_at = payload_at
        self.ok = ok
        self.indefinite = indefinite

    def length(self) -> Int:
        """`value` read as a container/string length. Negative means the
        argument overflowed a signed Int, which no real payload does."""
        return self.value


def read_head(payload: List[UInt8], at: Int) -> CborHead:
    if at < 0 or at >= len(payload):
        return CborHead(payload_at=at)

    var first = Int(payload[at])
    var major = first >> 5
    var info = first & 0x1F
    var cursor = at + 1

    if info < 24:
        return CborHead(major, info, info, cursor, True)

    var width: Int;
    if info == 24:
        width = 1
    elif info == 25:
        width = 2
    elif info == 26:
        width = 4
    elif info == 27:
        width = 8
    elif info == 31:
        # indefinite length: valid CBOR, but SurrealDB never emits it
        return CborHead(major, info, 0, cursor, True, True)
    else:
        return CborHead(payload_at=at)

    if cursor + width > len(payload):
        return CborHead(payload_at=at)
    var value = 0
    for i in range(width):
        value = (value << 8) | Int(payload[cursor + i])
    return CborHead(major, info, value, cursor + width, True)


def _f64_from_bits(bits: Int) -> Float64:
    return bitcast[DType.float64](UInt64(bits))


def _f32_from_bits(bits: Int) -> Float64:
    """Reinterpret the 4-byte pattern as a float. Converting it arithmetically
    would yield the integer value of the bits instead."""
    return Float64(bitcast[DType.float32](UInt32(bits)))


def _f16_from_bits(bits: Int) -> Float64:
    var sign = (bits >> 15) & 0x1
    var exp = (bits >> 10) & 0x1F
    var frac = bits & 0x3FF
    var out: Float64
    if exp == 0:
        out = Float64(frac) * (2.0 ** -24.0)
    elif exp == 31:
        out = Float64(0)  # inf/nan are not representable in SurrealQL
    else:
        out = (1.0 + Float64(frac) / 1024.0) * (2.0 ** Float64(exp - 15))
    return -out if sign == 1 else out


comptime _HEX = "0123456789abcdef"


def uuid_bytes_to_text(b: List[UInt8], start: Int) -> String:
    """16 bytes -> canonical 8-4-4-4-12 hex."""
    var out = List[UInt8](capacity=36)
    var hex = _HEX.as_bytes()
    for i in range(16):
        if i == 4 or i == 6 or i == 8 or i == 10:
            out.append(45)  # '-'
        var v = Int(b[start + i])
        out.append(hex[(v >> 4) & 0xF])
        out.append(hex[v & 0xF])
    return String(unsafe_from_utf8=Span(out))


def uuid_text_to_bytes(text: String) -> List[UInt8]:
    """Canonical or bare hex -> 16 bytes. Returns an empty list when `text`
    does not hold exactly 32 hex digits."""
    var out = List[UInt8](capacity=16)
    var b = text.as_bytes()
    var hi = -1
    for i in range(len(b)):
        var c = Int(b[i])
        if c == 45:  # '-'
            continue
        var nib: Int
        if c >= 48 and c <= 57:
            nib = c - 48
        elif c >= 97 and c <= 102:
            nib = c - 87
        elif c >= 65 and c <= 70:
            nib = c - 55
        else:
            return List[UInt8]()
        if hi < 0:
            hi = nib
        else:
            out.append(UInt8((hi << 4) | nib))
            hi = -1
    if hi >= 0 or len(out) != 16:
        return List[UInt8]()
    return out^


# --------------------------------------------------------------------------- #
# Encode                                                                       #
# --------------------------------------------------------------------------- #


def _write_head(major: Int, value: Int, mut out: List[UInt8]):
    var mt = UInt8(major << 5)
    if value < 24:
        out.append(mt | UInt8(value))
    elif value <= 0xFF:
        out.append(mt | UInt8(24))
        out.append(UInt8(value))
    elif value <= 0xFFFF:
        out.append(mt | UInt8(25))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    elif value <= 0xFFFFFFFF:
        out.append(mt | UInt8(26))
        for shift in range(24, -1, -8):
            out.append(UInt8((value >> shift) & 0xFF))
    else:
        out.append(mt | UInt8(27))
        for shift in range(56, -1, -8):
            out.append(UInt8((value >> shift) & 0xFF))


def _write_tag(tag: Int, mut out: List[UInt8]):
    _write_head(6, tag, out)


def _write_text(s: String, mut out: List[UInt8]):
    var b = s.as_bytes()
    _write_head(3, len(b), out)
    for i in range(len(b)):
        out.append(b[i])


def _write_bytes(b: List[UInt8], mut out: List[UInt8]):
    _write_head(2, len(b), out)
    for i in range(len(b)):
        out.append(b[i])


def _write_int(n: Int, mut out: List[UInt8]):
    if n >= 0:
        _write_head(0, n, out)
    else:
        _write_head(1, -1 - n, out)


def _write_float(f: Float64, mut out: List[UInt8]):
    out.append(UInt8(0xFB))
    var bits = Int(f.to_bits())
    for shift in range(56, -1, -8):
        out.append(UInt8((bits >> shift) & 0xFF))


def _write_secs_nanos(tag: Int, seconds: Int, nanos: Int, mut out: List[UInt8]):
    _write_tag(tag, out)
    _write_head(4, 2, out)
    _write_int(seconds, out)
    _write_int(nanos, out)


def encode_value(value: SurrealValue, mut out: List[UInt8]):
    var k = value.kind

    if k == ValueKind.NULL:
        out.append(UInt8(0xF6))
    elif k == ValueKind.NONE:
        _write_tag(CborTags.NONE, out)
        out.append(UInt8(0xF6))
    elif k == ValueKind.BOOL:
        out.append(UInt8(0xF5) if value.bool_val else UInt8(0xF4))
    elif k == ValueKind.INT:
        _write_int(value.int_val, out)
    elif k == ValueKind.FLOAT:
        _write_float(value.float_val, out)
    elif k == ValueKind.DECIMAL:
        _write_tag(CborTags.DECIMAL_STRING, out)
        _write_text(value.text, out)
    elif k == ValueKind.STRING:
        _write_text(value.text, out)
    elif k == ValueKind.BYTES:
        _write_bytes(value.bytes, out)
    elif k == ValueKind.ARRAY:
        _write_head(4, len(value.items), out)
        for i in range(len(value.items)):
            encode_value(value.items[i], out)
    elif k == ValueKind.SET:
        _write_tag(CborTags.SET, out)
        _write_head(4, len(value.items), out)
        for i in range(len(value.items)):
            encode_value(value.items[i], out)
    elif k == ValueKind.OBJECT:
        _write_head(5, len(value.keys), out)
        for i in range(len(value.keys)):
            _write_text(value.keys[i], out)
            encode_value(value.values[i], out)
    elif k == ValueKind.DATETIME:
        _write_secs_nanos(CborTags.CUSTOM_DATETIME, value.seconds, value.nanos, out)
    elif k == ValueKind.DURATION:
        # Tag 14 carries the [seconds, nanos] array; tag 13 is the string form.
        _write_secs_nanos(CborTags.DURATION_COMPACT, value.seconds, value.nanos, out)
    elif k == ValueKind.UUID:
        var raw = uuid_text_to_bytes(value.text)
        if len(raw) == 16:
            _write_tag(CborTags.SPEC_UUID, out)
            _write_bytes(raw, out)
        else:
            # not parseable as 16 bytes; fall back to the string form
            _write_tag(CborTags.UUID_STRING, out)
            _write_text(value.text, out)
    elif k == ValueKind.TABLE:
        _write_tag(CborTags.TABLE, out)
        _write_text(value.text, out)
    elif k == ValueKind.RECORD_ID:
        _write_tag(CborTags.RECORD_ID, out)
        _write_head(4, 2, out)
        _write_text(value.text, out)
        encode_value(value.record_id(), out)
    elif k == ValueKind.FILE:
        _write_tag(CborTags.FILE_POINTER, out)
        _write_head(4, 2, out)
        _write_text(value.text, out)
        _write_text(value.text2, out)
    elif k == ValueKind.FUTURE:
        _write_tag(CborTags.FUTURE, out)
        _write_text(value.text, out)
    elif k == ValueKind.RANGE:
        _write_tag(CborTags.RANGE, out)
        _write_head(4, 2, out)
        if value.has_begin():
            _write_tag(
                CborTags.BOUND_INCLUDED if value.begin_inclusive()
                else CborTags.BOUND_EXCLUDED,
                out,
            )
            encode_value(value.items[0], out)
        else:
            out.append(UInt8(0xF6))
        if value.has_end():
            _write_tag(
                CborTags.BOUND_INCLUDED if value.end_inclusive()
                else CborTags.BOUND_EXCLUDED,
                out,
            )
            encode_value(value.items[1], out)
        else:
            out.append(UInt8(0xF6))
    elif k == ValueKind.GEOMETRY_POINT:
        _write_tag(CborTags.GEOMETRY_POINT, out)
        _write_head(4, 2, out)
        _write_float(value.float_val, out)
        _write_float(value.float2, out)
    elif value.is_geometry():
        _write_tag(_geometry_tag(k), out)
        _write_head(4, len(value.items), out)
        for i in range(len(value.items)):
            encode_value(value.items[i], out)
    else:
        out.append(UInt8(0xF6))


def encode_value_bytes(value: SurrealValue) -> List[UInt8]:
    var out = List[UInt8]()
    encode_value(value, out)
    return out^


def _geometry_tag(kind: Int) -> Int:
    if kind == ValueKind.GEOMETRY_LINE:
        return CborTags.GEOMETRY_LINE
    if kind == ValueKind.GEOMETRY_POLYGON:
        return CborTags.GEOMETRY_POLYGON
    if kind == ValueKind.GEOMETRY_MULTI_POINT:
        return CborTags.GEOMETRY_MULTI_POINT
    if kind == ValueKind.GEOMETRY_MULTI_LINE:
        return CborTags.GEOMETRY_MULTI_LINE
    if kind == ValueKind.GEOMETRY_MULTI_POLYGON:
        return CborTags.GEOMETRY_MULTI_POLYGON
    if kind == ValueKind.GEOMETRY_COLLECTION:
        return CborTags.GEOMETRY_COLLECTION
    return CborTags.GEOMETRY_POINT


def _geometry_kind(tag: Int) -> Int:
    if tag == CborTags.GEOMETRY_LINE:
        return ValueKind.GEOMETRY_LINE
    if tag == CborTags.GEOMETRY_POLYGON:
        return ValueKind.GEOMETRY_POLYGON
    if tag == CborTags.GEOMETRY_MULTI_POINT:
        return ValueKind.GEOMETRY_MULTI_POINT
    if tag == CborTags.GEOMETRY_MULTI_LINE:
        return ValueKind.GEOMETRY_MULTI_LINE
    if tag == CborTags.GEOMETRY_MULTI_POLYGON:
        return ValueKind.GEOMETRY_MULTI_POLYGON
    if tag == CborTags.GEOMETRY_COLLECTION:
        return ValueKind.GEOMETRY_COLLECTION
    return ValueKind.GEOMETRY_POINT


# --------------------------------------------------------------------------- #
# Decode                                                                       #
# --------------------------------------------------------------------------- #


struct Decoded(Copyable, Movable, Deinitable):
    """A decoded value plus the offset just past it."""

    var value: SurrealValue
    var next: Int

    def __deinit__(deinit self):
        pass

    def __init__(out self, var value: SurrealValue, next: Int):
        self.value = value^
        self.next = next

    def take(mut self) -> SurrealValue:
        """Transfer the value out; see `SurrealValue.take_items`."""
        var out = SurrealValue()
        swap(out, self.value)
        return out^


def _text_at(payload: List[UInt8], head: CborHead) -> String:
    var stop = head.payload_at + head.value
    if head.value < 0 or stop > len(payload):
        return ""
    var out = List[UInt8](capacity=head.value)
    for i in range(head.payload_at, stop):
        out.append(payload[i])
    return String(unsafe_from_utf8=Span(out))


def decode_value_at(payload: List[UInt8], at: Int) raises -> Decoded:
    var head = read_head(payload, at)
    if not head.ok:
        fail_decode("cbor: malformed item at offset " + String(at))
    if head.indefinite:
        fail_decode("cbor: indefinite-length items are not supported")

    var major = head.major
    # For the length-prefixed majors, a negative argument means the length
    # overflowed a signed Int; nothing legitimate produces that.
    if major >= 2 and major <= 5 and head.value < 0:
        fail_decode("cbor: item at offset " + String(at) + " has an invalid length")

    if major == 0:
        return Decoded(SurrealValue.integer(head.value), head.payload_at)
    if major == 1:
        return Decoded(SurrealValue.integer(-1 - head.value), head.payload_at)

    if major == 2:
        var stop = head.payload_at + head.value
        if stop > len(payload):
            fail_decode("cbor: byte string runs past the end of the payload")
        var raw = List[UInt8](capacity=head.value)
        for i in range(head.payload_at, stop):
            raw.append(payload[i])
        return Decoded(SurrealValue.raw_bytes(raw^), stop)

    if major == 3:
        var stop = head.payload_at + head.value
        if stop > len(payload):
            fail_decode("cbor: text string runs past the end of the payload")
        return Decoded(SurrealValue.string(_text_at(payload, head)), stop)

    if major == 4:
        var items = List[SurrealValue]()
        var cursor = head.payload_at
        for _ in range(head.value):
            var item = decode_value_at(payload, cursor)
            cursor = item.next
            items.append(item.take())
        return Decoded(SurrealValue.array(items^), cursor)

    if major == 5:
        var obj = SurrealValue.object()
        var cursor = head.payload_at
        for _ in range(head.value):
            var key = decode_value_at(payload, cursor)
            var key_text = key.value.as_string(key.value.to_surql())
            cursor = key.next
            var val = decode_value_at(payload, cursor)
            cursor = val.next
            obj.set(key_text, val.take())
        return Decoded(obj^, cursor)

    if major == 6:
        return _decode_tagged(payload, head)

    if major == 7:
        var info = head.info
        if info == 20:
            return Decoded(SurrealValue.boolean(False), head.payload_at)
        if info == 21:
            return Decoded(SurrealValue.boolean(True), head.payload_at)
        if info == 22:
            return Decoded(SurrealValue.null(), head.payload_at)
        if info == 23:
            return Decoded(SurrealValue.none(), head.payload_at)
        if info == 25:
            return Decoded(
                SurrealValue.floating(_f16_from_bits(head.value)), head.payload_at
            )
        if info == 26:
            return Decoded(
                SurrealValue.floating(_f32_from_bits(head.value)), head.payload_at
            )
        if info == 27:
            return Decoded(
                SurrealValue.floating(_f64_from_bits(head.value)), head.payload_at
            )
        return Decoded(SurrealValue.null(), head.payload_at)

    fail_decode("cbor: unsupported major type " + String(major))
    return Decoded(SurrealValue.null(), at)


def _decode_tagged(payload: List[UInt8], head: CborHead) raises -> Decoded:
    var tag = head.value
    var inner = decode_value_at(payload, head.payload_at)
    var next = inner.next
    var v = inner.take()

    if tag == CborTags.NONE:
        return Decoded(SurrealValue.none(), next)

    if tag == CborTags.TABLE:
        return Decoded(SurrealValue.table(v.as_string()), next)

    if tag == CborTags.RECORD_ID:
        # `[table, id]`; a bare string is the StringRecordId spelling.
        if v.kind == ValueKind.STRING:
            return Decoded(_parse_string_record_id(v.text), next)
        if v.is_array() and len(v.items) >= 2:
            var table = v.items[0].as_string()
            return Decoded(SurrealValue.record(table, v.items[1].copy()), next)
        fail_decode("cbor: tag 8 (record id) has an unexpected payload")

    if tag == CborTags.UUID_STRING:
        return Decoded(SurrealValue.uuid(v.as_string()), next)

    if tag == CborTags.SPEC_UUID:
        if v.kind == ValueKind.BYTES and len(v.bytes) == 16:
            return Decoded(SurrealValue.uuid(uuid_bytes_to_text(v.bytes, 0)), next)
        return Decoded(SurrealValue.uuid(v.as_string()), next)

    if tag == CborTags.DECIMAL_STRING:
        return Decoded(SurrealValue.decimal(v.as_string()), next)

    if tag == CborTags.SPEC_DATETIME:
        return Decoded(_parse_rfc3339(v.as_string()), next)

    if tag == CborTags.CUSTOM_DATETIME:
        if v.is_array() and len(v.items) >= 1:
            var nanos = v.items[1].as_int() if len(v.items) > 1 else 0
            return Decoded(SurrealValue.datetime(v.items[0].as_int(), nanos), next)
        fail_decode("cbor: tag 12 (datetime) expects [seconds, nanos]")

    if tag == CborTags.DURATION_STRING:
        return Decoded(_parse_duration_text(v.as_string()), next)

    if tag == CborTags.DURATION_COMPACT:
        if v.is_array():
            var secs = v.items[0].as_int() if len(v.items) > 0 else 0
            var nanos = v.items[1].as_int() if len(v.items) > 1 else 0
            return Decoded(SurrealValue.duration(secs, nanos), next)
        fail_decode("cbor: tag 14 (duration) expects [seconds, nanos]")

    if tag == CborTags.FUTURE:
        return Decoded(SurrealValue.future(v.as_string()), next)

    if tag == CborTags.FILE_POINTER:
        if v.is_array() and len(v.items) >= 2:
            return Decoded(
                SurrealValue.file(v.items[0].as_string(), v.items[1].as_string()), next
            )
        fail_decode("cbor: tag 55 (file) expects [bucket, key]")

    if tag == CborTags.SET:
        if not v.is_array():
            fail_decode("cbor: tag 56 (set) expects an array")
        return Decoded(SurrealValue.set_of(v.take_items()), next)

    if tag == CborTags.BOUND_INCLUDED or tag == CborTags.BOUND_EXCLUDED:
        # A bound outside a range is just its inner value; the range decoder
        # below reads the tags itself.
        return Decoded(v^, next)

    if tag == CborTags.RANGE:
        return Decoded(_decode_range(payload, head), next)

    if tag == CborTags.GEOMETRY_POINT:
        if v.is_array() and len(v.items) >= 2:
            return Decoded(
                SurrealValue.point(v.items[0].as_float(), v.items[1].as_float()), next
            )
        fail_decode("cbor: tag 88 (point) expects [longitude, latitude]")

    if tag >= CborTags.GEOMETRY_LINE and tag <= CborTags.GEOMETRY_COLLECTION:
        if not v.is_array():
            fail_decode("cbor: geometry tag " + String(tag) + " expects an array")
        return Decoded(SurrealValue.geometry(_geometry_kind(tag), v.take_items()), next)

    # Unknown tag: keep the inner value rather than losing it.
    return Decoded(v^, next)


def _decode_range(payload: List[UInt8], head: CborHead) raises -> SurrealValue:
    """Re-reads the tag-49 payload so the 50/51 bound tags are visible."""
    var arr = read_head(payload, head.payload_at)
    if not arr.ok or arr.major != 4 or arr.value < 2:
        fail_decode("cbor: tag 49 (range) expects a 2-element array")

    var begin: Optional[SurrealValue] = None
    var begin_inc = False
    var end: Optional[SurrealValue] = None
    var end_inc = False

    var cursor = arr.payload_at
    for slot in range(2):
        var bound_head = read_head(payload, cursor)
        if not bound_head.ok:
            fail_decode("cbor: malformed range bound")
        if bound_head.major == 6 and (
            bound_head.value == CborTags.BOUND_INCLUDED
            or bound_head.value == CborTags.BOUND_EXCLUDED
        ):
            var inner = decode_value_at(payload, bound_head.payload_at)
            var inclusive = bound_head.value == CborTags.BOUND_INCLUDED
            if slot == 0:
                begin = Optional(inner.value.copy())
                begin_inc = inclusive
            else:
                end = Optional(inner.value.copy())
                end_inc = inclusive
            cursor = inner.next
        else:
            # an unbounded side is encoded as null
            var inner = decode_value_at(payload, cursor)
            cursor = inner.next

    return SurrealValue.range(begin^, begin_inc, end^, end_inc)


def _parse_string_record_id(text: String) -> SurrealValue:
    """`table:id` -> a record value; falls back to a plain string."""
    var b = text.as_bytes()
    for i in range(len(b)):
        if b[i] == 58:  # ':'
            var table = List[UInt8](capacity=i)
            for k in range(i):
                table.append(b[k])
            var rest = List[UInt8](capacity=len(b) - i - 1)
            for k in range(i + 1, len(b)):
                rest.append(b[k])
            return SurrealValue.record_str(
                String(unsafe_from_utf8=Span(table)),
                String(unsafe_from_utf8=Span(rest)),
            )
    return SurrealValue.string(text)


def _digits(b: Span[UInt8, _], start: Int, count: Int) -> Int:
    var out = 0
    for i in range(start, start + count):
        if i >= len(b):
            return out
        var c = Int(b[i])
        if c < 48 or c > 57:
            return out
        out = out * 10 + (c - 48)
    return out


def _days_from_civil(y: Int, m: Int, d: Int) -> Int:
    var yy = y - 1 if m <= 2 else y
    var era = (yy if yy >= 0 else yy - 399) // 400
    var yoe = yy - era * 400
    var mp = m + 9 if m <= 2 else m - 3
    var doy = (153 * mp + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def _parse_rfc3339(text: String) -> SurrealValue:
    """`YYYY-MM-DDTHH:MM:SS[.frac]Z`. Offsets other than Z are not produced by
    SurrealDB, so anything unparseable degrades to the epoch."""
    var b = text.as_bytes()
    if len(b) < 19:
        return SurrealValue.datetime(0, 0)
    var year = _digits(b, 0, 4)
    var month = _digits(b, 5, 2)
    var day = _digits(b, 8, 2)
    var hour = _digits(b, 11, 2)
    var minute = _digits(b, 14, 2)
    var second = _digits(b, 17, 2)
    var seconds = _days_from_civil(year, month, day) * 86400
    seconds += hour * 3600 + minute * 60 + second

    var nanos = 0
    if len(b) > 19 and b[19] == 46:  # '.'
        var scale = 100000000
        var i = 20
        while i < len(b) and Int(b[i]) >= 48 and Int(b[i]) <= 57 and scale > 0:
            nanos += (Int(b[i]) - 48) * scale
            scale //= 10
            i += 1
    return SurrealValue.datetime(seconds, nanos)


def _parse_duration_text(text: String) -> SurrealValue:
    """`1h30m`, `250ms`, `1w2d`. Units may repeat and appear in any order."""
    var b = text.as_bytes()
    var seconds = 0
    var nanos = 0
    var i = 0
    while i < len(b):
        var n = 0
        var saw_digit = False
        while i < len(b) and Int(b[i]) >= 48 and Int(b[i]) <= 57:
            n = n * 10 + (Int(b[i]) - 48)
            saw_digit = True
            i += 1
        if not saw_digit:
            break
        var unit_start = i
        while i < len(b) and not (Int(b[i]) >= 48 and Int(b[i]) <= 57):
            i += 1
        var unit = List[UInt8](capacity=i - unit_start)
        for k in range(unit_start, i):
            unit.append(b[k])
        var u = String(unsafe_from_utf8=Span(unit))
        if u == "ns":
            nanos += n
        elif u == "us" or u == "µs":
            nanos += n * 1000
        elif u == "ms":
            nanos += n * 1000000
        elif u == "s":
            seconds += n
        elif u == "m":
            seconds += n * 60
        elif u == "h":
            seconds += n * 3600
        elif u == "d":
            seconds += n * 86400
        elif u == "w":
            seconds += n * 604800
        elif u == "y":
            seconds += n * 31536000
    seconds += nanos // 1000000000
    nanos = nanos % 1000000000
    return SurrealValue.duration(seconds, nanos)


def decode_value(payload: List[UInt8]) raises -> SurrealValue:
    if len(payload) == 0:
        return SurrealValue.null()
    var decoded = decode_value_at(payload, 0)
    return decoded.take()
