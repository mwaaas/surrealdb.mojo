# Drop-in JSON counterpart of CborCodec. RpcRequest.params items are
# pre-encoded JSON bytes; encode_rpc_request splices them into the
# `params` array verbatim. Decoder is shallow: top-level id/result/error
# only.

from std.collections import List, Optional

from ..types import RpcErrorObject, RpcRequest, RpcResponse
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


def _append_bytes(mut buf: List[UInt8], s: String):
    for b in s.as_bytes():
        buf.append(b)


def _escape_into(mut buf: List[UInt8], s: String):
    buf.append(UInt8(0x22))  # opening quote
    for i in range(s.byte_length()):
        var c = byte_str(s, i, i + 1)
        if c == '"':
            buf.append(UInt8(0x5C))  # \
            buf.append(UInt8(0x22))  # "
        elif c == "\\":
            buf.append(UInt8(0x5C))
            buf.append(UInt8(0x5C))
        elif c == "\n":
            buf.append(UInt8(0x5C))
            buf.append(UInt8(0x6E))  # n
        elif c == "\r":
            buf.append(UInt8(0x5C))
            buf.append(UInt8(0x72))  # r
        elif c == "\t":
            buf.append(UInt8(0x5C))
            buf.append(UInt8(0x74))  # t
        else:
            for b in c.as_bytes():
                buf.append(b)
    buf.append(UInt8(0x22))  # closing quote


def encode_string_literal(s: String) -> List[UInt8]:
    var out = List[UInt8]()
    _escape_into(out, s)
    return out^


def encode_int_literal(n: Int) -> List[UInt8]:
    var out = List[UInt8]()
    _append_bytes(out, String(n))
    return out^


struct JsonCodec(Copyable, Movable):

    def __init__(out self):
        pass

    # ----- value encoders -------------------------------------------------

    def encode_text(self, s: String) -> List[UInt8]:
        return encode_string_literal(s)

    def encode_int(self, n: Int) -> List[UInt8]:
        return encode_int_literal(n)

    def encode_bool(self, b: Bool) -> List[UInt8]:
        var out = List[UInt8]()
        if b:
            _append_bytes(out, "true")
        else:
            _append_bytes(out, "false")
        return out^

    def encode_null(self) -> List[UInt8]:
        var out = List[UInt8]()
        _append_bytes(out, "null")
        return out^

    def encode_empty_object(self) -> List[UInt8]:
        var out = List[UInt8]()
        _append_bytes(out, "{}")
        return out^

    def encode_raw(self, raw_json: String) -> List[UInt8]:
        """Splices a pre-formed JSON fragment in as-is."""
        var out = List[UInt8]()
        _append_bytes(out, raw_json)
        return out^

    # ----- request envelope ----------------------------------------------

    def encode_rpc_request(self, request: RpcRequest) -> List[UInt8]:
        var out = List[UInt8]()
        _append_bytes(out, '{"id":')
        _escape_into(out, request.id)
        _append_bytes(out, ',"method":')
        _escape_into(out, request.method)

        if request.has_params:
            _append_bytes(out, ',"params":[')
            for i in range(len(request.params)):
                if i > 0:
                    out.append(UInt8(0x2C))  # ,
                for b in request.params[i]:
                    out.append(b)
            out.append(UInt8(0x5D))  # ]

        if request.session:
            _append_bytes(out, ',"session":')
            _escape_into(out, request.session.value())

        if request.txn:
            _append_bytes(out, ',"txn":')
            _escape_into(out, request.txn.value())

        out.append(UInt8(0x7D))  # }
        return out^

    # ----- response envelope ---------------------------------------------

    def decode_rpc_response(self, payload: List[UInt8]) raises -> RpcResponse:
        """Top-level walk only: captures id, error.code, error.message;
        keeps the raw `result` bytes and also stores them as text."""
        var response = RpcResponse(result_raw=payload.copy())
        if len(payload) == 0:
            response.result = Optional(String("null"))
            return response^

        var s = String(unsafe_from_utf8=Span(payload))
        var i = _skip_ws(s, 0)
        if i >= s.byte_length() or not matches_at(s, i, "{"):
            response.result = Optional(s)
            return response^
        i += 1

        while i < s.byte_length():
            i = _skip_ws(s, i)
            if i < s.byte_length() and matches_at(s, i, "}"):
                break
            var key_pair = _parse_string(s, i)
            var key = key_pair[0]
            i = _skip_ws(s, key_pair[1])
            if i >= s.byte_length() or not matches_at(s, i, ":"):
                break
            i = _skip_ws(s, i + 1)

            var value_start = i
            var value_end = _skip_value(s, i)
            var value_text = (byte_str(s, value_start, value_end))

            if key == "id":
                if value_text != "null":
                    var id_pair = _parse_string(s, value_start)
                    response.id = Optional(id_pair[0])
            elif key == "result":
                var bytes = List[UInt8]()
                for k in range(value_start, value_end):
                    bytes.append(payload[k])
                response.result_raw = bytes.copy()
                response.result = Optional(value_text)
            elif key == "error":
                response.error = _parse_error_object(s, value_start, value_end)

            i = _skip_ws(s, value_end)
            if i < s.byte_length() and matches_at(s, i, ","):
                i += 1

        if not response.result:
            response.result = Optional(String("null"))
        return response^


# ----- shared parsing helpers ---------------------------------------------


def _skip_ws(s: String, start: Int) -> Int:
    var i = start
    while i < s.byte_length():
        var c = byte_str(s, i, i + 1)
        if c == " " or c == "\t" or c == "\n" or c == "\r":
            i += 1
        else:
            return i
    return i


def _parse_string(s: String, start: Int) raises -> Tuple[String, Int]:
    if start >= s.byte_length() or not matches_at(s, start, '"'):
        return Tuple(String(""), start)
    var i = start + 1
    var out = String("")
    while i < s.byte_length():
        var c = byte_str(s, i, i + 1)
        if c == '"':
            return Tuple(out^, i + 1)
        if c == "\\" and i + 1 < s.byte_length():
            var esc = byte_str(s, i + 1, i + 2)
            if esc == '"':
                out += '"'
            elif esc == "\\":
                out += "\\"
            elif esc == "/":
                out += "/"
            elif esc == "n":
                out += "\n"
            elif esc == "r":
                out += "\r"
            elif esc == "t":
                out += "\t"
            else:
                out += esc
            i += 2
        else:
            out += c
            i += 1
    return Tuple(out^, i)


def _skip_value(s: String, start: Int) -> Int:
    var i = _skip_ws(s, start)
    if i >= s.byte_length():
        return i
    var c = byte_str(s, i, i + 1)
    if c == '"':
        # walk past the closing quote, honouring escapes
        i += 1
        while i < s.byte_length():
            var d = byte_str(s, i, i + 1)
            if d == "\\" and i + 1 < s.byte_length():
                i += 2
                continue
            if d == '"':
                return i + 1
            i += 1
        return i
    if c == "{" or c == "[":
        var open_ch = c
        var close_ch = "}" if c == "{" else "]"
        var depth = 1
        i += 1
        while i < s.byte_length() and depth > 0:
            var d = byte_str(s, i, i + 1)
            if d == '"':
                # skip string
                i += 1
                while i < s.byte_length():
                    var e = byte_str(s, i, i + 1)
                    if e == "\\" and i + 1 < s.byte_length():
                        i += 2
                        continue
                    if e == '"':
                        i += 1
                        break
                    i += 1
            elif d == open_ch:
                depth += 1
                i += 1
            elif d == close_ch:
                depth -= 1
                i += 1
            else:
                i += 1
        return i
    # bare token: number, true, false, null
    while i < s.byte_length():
        var d = byte_str(s, i, i + 1)
        if d == "," or d == "}" or d == "]" or d == " " or d == "\t" or d == "\n" or d == "\r":
            return i
        i += 1
    return i


def _parse_error_object(s: String, start: Int, stop: Int) -> Optional[RpcErrorObject]:
    var i = _skip_ws(s, start)
    if i >= stop or not matches_at(s, i, "{"):
        return None
    i += 1
    var code = -1
    var message = String("")
    while i < stop:
        i = _skip_ws(s, i)
        if i < stop and matches_at(s, i, "}"):
            break
        try:
            var key_pair = _parse_string(s, i)
            var key = key_pair[0]
            i = _skip_ws(s, key_pair[1])
            if i >= stop or not matches_at(s, i, ":"):
                break
            i = _skip_ws(s, i + 1)
            var value_start = i
            var value_end = _skip_value(s, i)
            if key == "code":
                code = atol((byte_str(s, value_start, value_end)))
            elif key == "message":
                var msg_pair = _parse_string(s, value_start)
                message = msg_pair[0]
            i = _skip_ws(s, value_end)
            if i < stop and matches_at(s, i, ","):
                i += 1
        except:
            break
    return Optional(RpcErrorObject(code, message))
