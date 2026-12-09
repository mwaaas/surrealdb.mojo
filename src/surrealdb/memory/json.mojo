# A small, self-contained JSON layer for the AgentMemory client.
#
# `JsonValue` is a parsed JSON tree (the same recursive-struct shape the CBOR
# decoder uses). `parse_json` turns a response body into one. `JsonBuilder`
# assembles request bodies field-by-field with correct escaping and comma
# handling, so the client code reads as a list of fields rather than manual
# string concatenation.
#
# Scope: object, array, string, number, bool, and null. Numbers keep their raw
# token so a caller can read them as either an integer or a float without a
# lossy round-trip through one machine type.

from std.collections import List, Optional
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


# --------------------------------------------------------------------------- #
# Parsed value tree                                                           #
# --------------------------------------------------------------------------- #


struct JsonValue(Copyable, Movable, Deinitable):
    var kind: String  # "null" | "bool" | "number" | "string" | "array" | "object"
    var bool_val: Bool
    var num_text: String
    var text_val: String
    var array_items: List[JsonValue]
    var obj_keys: List[String]
    var obj_vals: List[JsonValue]

    # Mojo 1.0 resolves Deinitable structurally, so a self-referential
    # field (List[Self]) needs an explicit __deinit__ to break the cycle.
    def __deinit__(deinit self):
        pass

    def __init__(out self):
        self.kind = "null"
        self.bool_val = False
        self.num_text = ""
        self.text_val = ""
        self.array_items = List[JsonValue]()
        self.obj_keys = List[String]()
        self.obj_vals = List[JsonValue]()

    @staticmethod
    def null() -> JsonValue:
        return JsonValue()

    @staticmethod
    def boolean(b: Bool) -> JsonValue:
        var v = JsonValue()
        v.kind = "bool"
        v.bool_val = b
        return v^

    @staticmethod
    def number(token: String) -> JsonValue:
        var v = JsonValue()
        v.kind = "number"
        v.num_text = token
        return v^

    @staticmethod
    def string(s: String) -> JsonValue:
        var v = JsonValue()
        v.kind = "string"
        v.text_val = s
        return v^

    # ----- inspection -----------------------------------------------------

    def is_null(self) -> Bool:
        return self.kind == "null"

    def is_object(self) -> Bool:
        return self.kind == "object"

    def is_array(self) -> Bool:
        return self.kind == "array"

    def as_int(self) raises -> Int:
        if self.kind == "number":
            return atol(self.num_text)
        return 0

    def as_float(self) raises -> Float64:
        if self.kind == "number":
            return atof(self.num_text)
        return 0.0

    def as_string(self) -> String:
        return self.text_val

    def as_bool(self) -> Bool:
        return self.bool_val

    def count(self) -> Int:
        return len(self.array_items)

    def at(self, index: Int) -> JsonValue:
        return self.array_items[index].copy()

    # ----- object accessors ----------------------------------------------

    def get(self, key: String) -> Optional[JsonValue]:
        for i in range(len(self.obj_keys)):
            if self.obj_keys[i] == key:
                return Optional(self.obj_vals[i].copy())
        return None

    def get_str(self, key: String) -> Optional[String]:
        var v = self.get(key)
        if v and v.value().kind == "string":
            return Optional(v.value().text_val)
        return None

    def get_str_or(self, key: String, default: String) -> String:
        var v = self.get_str(key)
        return v.value() if v else default

    def get_int_or(self, key: String, default: Int) raises -> Int:
        var v = self.get(key)
        if v and v.value().kind == "number":
            return v.value().as_int()
        return default

    def get_float_or(self, key: String, default: Float64) raises -> Float64:
        var v = self.get(key)
        if v and v.value().kind == "number":
            return v.value().as_float()
        return default

    def get_bool_or(self, key: String, default: Bool) -> Bool:
        var v = self.get(key)
        if v and v.value().kind == "bool":
            return v.value().bool_val
        return default


# --------------------------------------------------------------------------- #
# Parser                                                                       #
# --------------------------------------------------------------------------- #


def parse_json(s: String) raises -> JsonValue:
    var pair = _parse_value(s, _skip_ws(s, 0))
    return pair[0].copy()


def _skip_ws(s: String, start: Int) -> Int:
    var i = start
    while i < s.byte_length():
        var c = byte_str(s, i, i + 1)
        if c == " " or c == "\t" or c == "\n" or c == "\r":
            i += 1
        else:
            return i
    return i


def _parse_value(s: String, start: Int) raises -> Tuple[JsonValue, Int]:
    var i = _skip_ws(s, start)
    if i >= s.byte_length():
        return Tuple(JsonValue.null(), i)
    var c = byte_str(s, i, i + 1)
    if c == "{":
        return _parse_object(s, i)
    if c == "[":
        return _parse_array(s, i)
    if c == '"':
        var sp = _parse_string(s, i)
        return Tuple(JsonValue.string(sp[0]), sp[1])
    if c == "t":
        return Tuple(JsonValue.boolean(True), i + 4)
    if c == "f":
        return Tuple(JsonValue.boolean(False), i + 5)
    if c == "n":
        return Tuple(JsonValue.null(), i + 4)
    return _parse_number(s, i)


def _parse_object(s: String, start: Int) raises -> Tuple[JsonValue, Int]:
    var v = JsonValue()
    v.kind = "object"
    var i = start + 1  # past '{'
    while i < s.byte_length():
        i = _skip_ws(s, i)
        if i < s.byte_length() and matches_at(s, i, "}"):
            return Tuple(v^, i + 1)
        var key_pair = _parse_string(s, i)
        var key = key_pair[0]
        i = _skip_ws(s, key_pair[1])
        if i >= s.byte_length() or not matches_at(s, i, ":"):
            return Tuple(v^, i)
        var val_pair = _parse_value(s, i + 1)
        v.obj_keys.append(key)
        v.obj_vals.append(val_pair[0].copy())
        i = _skip_ws(s, val_pair[1])
        if i < s.byte_length() and matches_at(s, i, ","):
            i += 1
    return Tuple(v^, i)


def _parse_array(s: String, start: Int) raises -> Tuple[JsonValue, Int]:
    var v = JsonValue()
    v.kind = "array"
    var i = start + 1  # past '['
    while i < s.byte_length():
        i = _skip_ws(s, i)
        if i < s.byte_length() and matches_at(s, i, "]"):
            return Tuple(v^, i + 1)
        var item = _parse_value(s, i)
        v.array_items.append(item[0].copy())
        i = _skip_ws(s, item[1])
        if i < s.byte_length() and matches_at(s, i, ","):
            i += 1
    return Tuple(v^, i)


def _parse_number(s: String, start: Int) -> Tuple[JsonValue, Int]:
    var i = start
    while i < s.byte_length():
        var c = byte_str(s, i, i + 1)
        if (
            c == "-"
            or c == "+"
            or c == "."
            or c == "e"
            or c == "E"
            or (c >= "0" and c <= "9")
        ):
            i += 1
        else:
            break
    return Tuple(JsonValue.number((byte_str(s, start, i))), i)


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
                i += 2
            elif esc == "\\":
                out += "\\"
                i += 2
            elif esc == "/":
                out += "/"
                i += 2
            elif esc == "n":
                out += "\n"
                i += 2
            elif esc == "r":
                out += "\r"
                i += 2
            elif esc == "t":
                out += "\t"
                i += 2
            elif esc == "b":
                out += chr(0x08)
                i += 2
            elif esc == "f":
                out += chr(0x0C)
                i += 2
            elif esc == "u" and i + 5 < s.byte_length():
                var cp = _parse_hex4((byte_str(s, i + 2, i + 6)))
                # Combine a UTF-16 surrogate pair when present.
                if (
                    cp >= 0xD800
                    and cp <= 0xDBFF
                    and i + 11 < s.byte_length()
                    and matches_at(s, i + 6, "\\u")
                ):
                    var low = _parse_hex4((byte_str(s, i + 8, i + 12)))
                    if low >= 0xDC00 and low <= 0xDFFF:
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00)
                        out += chr(cp)
                        i += 12
                    else:
                        out += chr(cp)
                        i += 6
                else:
                    out += chr(cp)
                    i += 6
            else:
                out += esc
                i += 2
        else:
            out += c
            i += 1
    return Tuple(out^, i)


def _parse_hex4(h: String) raises -> Int:
    var value = 0
    for i in range(h.byte_length()):
        var c = byte_str(h, i, i + 1)
        value <<= 4
        if c >= "0" and c <= "9":
            value += ord(c) - ord("0")
        elif c >= "a" and c <= "f":
            value += ord(c) - ord("a") + 10
        elif c >= "A" and c <= "F":
            value += ord(c) - ord("A") + 10
    return value


# --------------------------------------------------------------------------- #
# Builder                                                                      #
# --------------------------------------------------------------------------- #


def _escape_into(mut buf: String, s: String):
    buf += '"'
    for i in range(s.byte_length()):
        var c = byte_str(s, i, i + 1)
        if c == '"':
            buf += '\\"'
        elif c == "\\":
            buf += "\\\\"
        elif c == "\n":
            buf += "\\n"
        elif c == "\r":
            buf += "\\r"
        elif c == "\t":
            buf += "\\t"
        else:
            buf += c
    buf += '"'


def json_escape(s: String) -> String:
    var out = String("")
    _escape_into(out, s)
    return out^


struct JsonBuilder(Copyable, Movable):
    """Accumulates a single JSON object body. Fields are emitted in call order;
    commas are inserted automatically. `omit`-style helpers are provided by the
    caller simply not calling the field method, which mirrors the reference
    SDKs dropping `undefined` keys."""

    var _buf: String
    var _count: Int
    var _open: Bool

    def __init__(out self):
        self._buf = String("{")
        self._count = 0
        self._open = True

    def _sep(mut self):
        if self._count > 0:
            self._buf += ","
        self._count += 1

    def field_str(mut self, key: String, value: String):
        self._sep()
        _escape_into(self._buf, key)
        self._buf += ":"
        _escape_into(self._buf, value)

    def field_int(mut self, key: String, value: Int):
        self._sep()
        _escape_into(self._buf, key)
        self._buf += ":" + String(value)

    def field_bool(mut self, key: String, value: Bool):
        self._sep()
        _escape_into(self._buf, key)
        self._buf += ":" + ("true" if value else "false")

    def field_float(mut self, key: String, value: Float64):
        self._sep()
        _escape_into(self._buf, key)
        self._buf += ":" + String(value)

    def field_raw(mut self, key: String, raw_json: String):
        """Splice a pre-formed JSON fragment (object/array) in verbatim."""
        self._sep()
        _escape_into(self._buf, key)
        self._buf += ":" + raw_json

    def field_str_array(mut self, key: String, values: List[String]):
        self._sep()
        _escape_into(self._buf, key)
        self._buf += ":["
        for i in range(len(values)):
            if i > 0:
                self._buf += ","
            _escape_into(self._buf, values[i])
        self._buf += "]"

    def finish(mut self) -> String:
        if self._open:
            self._buf += "}"
            self._open = False
        return self._buf


def str_array_json(values: List[String]) -> String:
    var out = String("[")
    for i in range(len(values)):
        if i > 0:
            out += ","
        _escape_into(out, values[i])
    out += "]"
    return out^
