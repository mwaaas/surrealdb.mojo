# Minimal HTTP/1.1 client for the AgentMemory REST surface.
#
# This sits directly on the socket and TLS primitives the SurrealDB transport
# already ships (`TcpSocket`, `TlsConnection`), so the AgentMemory client adds no
# new third-party dependency. It generalises the SurrealDB RPC client in the
# two ways the REST surface needs: arbitrary methods (GET/POST/PUT/PATCH/
# DELETE) and an open-ended header set (`API-KEY`, `Idempotency-Key`, custom
# `Accept`/`Content-Type`, multipart bodies).
#
# Framing: requests send `Connection: close`, so the response is read to EOF.
# `Content-Length` and `Transfer-Encoding: chunked` bodies are both decoded.
# Reading to EOF is also what lets `/chat` Server-Sent Events be collected
# synchronously: the server streams its frames and closes, and the whole
# stream is then handed to the SSE parser.

from std.collections import List, Optional

from ..transport._http_client import HttpUrl, parse_http_url
from ..transport._socket import TcpSocket
from ..transport._tls import TlsConnection, HTTPS_BUILT

from .errors import fail_transport
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


struct Header(Copyable, Movable):
    var name: String
    var value: String

    def __init__(out self, name: String, value: String):
        self.name = name
        self.value = value


struct HttpResponse(Copyable, Movable):
    var status: Int
    var header_block: String
    var body: List[UInt8]

    def __init__(
        out self, status: Int, header_block: String, var body: List[UInt8]
    ):
        self.status = status
        self.header_block = header_block
        self.body = body^

    def header(self, name_lower: String) -> Optional[String]:
        return _header_value(self.header_block, name_lower)

    def body_text(self) -> String:
        if len(self.body) == 0:
            return String("")
        return String(unsafe_from_utf8=Span(self.body))


def _build_head(
    url: HttpUrl, method: String, headers: List[Header], body_len: Int
) -> String:
    var head = method + " " + url.path + " HTTP/1.1\r\n"
    head += "Host: " + url.host + ":" + String(url.port) + "\r\n"
    head += "Connection: close\r\n"
    head += "Content-Length: " + String(body_len) + "\r\n"
    for i in range(len(headers)):
        head += headers[i].name + ": " + headers[i].value + "\r\n"
    head += "\r\n"
    return head^


def _read_to_eof_tcp(
    url: HttpUrl, head: String, body: List[UInt8], timeout_s: Int
) raises -> List[UInt8]:
    var sock = TcpSocket(url.host, url.port, timeout_seconds=timeout_s)
    sock.write_all(Span(head.as_bytes()))
    if len(body) > 0:
        sock.write_all(Span(body))
    var raw = List[UInt8]()
    while True:
        var got = sock.read_some(raw, 8192)
        if got == 0:
            break
    sock.close()
    return raw^


def _read_to_eof_tls(
    url: HttpUrl,
    head: String,
    body: List[UInt8],
    timeout_s: Int,
    tls_insecure: Bool,
) raises -> List[UInt8]:
    comptime if not HTTPS_BUILT:
        fail_transport(
            "https/wss transport requires building with `-D HTTPS=1` and"
            " `-Xlinker -lssl -Xlinker -lcrypto`"
        )
        return List[UInt8]()

    comptime if HTTPS_BUILT:
        var conn = TlsConnection(
            url.host, url.port, timeout_seconds=timeout_s, insecure=tls_insecure
        )
        conn.write_all(Span(head.as_bytes()))
        if len(body) > 0:
            conn.write_all(Span(body))
        var raw = List[UInt8]()
        while True:
            var got = conn.read_some(raw, 8192)
            if got == 0:
                break
        conn.close()
        return raw^
    return List[UInt8]()


def http_request(
    url: HttpUrl,
    method: String,
    headers: List[Header],
    body: List[UInt8],
    timeout_ms: Int,
    tls_insecure: Bool = False,
) raises -> HttpResponse:
    var timeout_s = timeout_ms // 1000
    if timeout_s < 1:
        timeout_s = 1

    var head = _build_head(url, method, headers, len(body))

    var raw: List[UInt8]
    if url.scheme == "https":
        raw = _read_to_eof_tls(url, head, body, timeout_s, tls_insecure)
    else:
        raw = _read_to_eof_tcp(url, head, body, timeout_s)

    var header_end = _find_double_crlf(raw)
    if header_end < 0:
        fail_transport("http response has no header terminator")
        return HttpResponse(-1, "", List[UInt8]())

    var status_eol = -1
    for i in range(header_end - 4):
        if raw[i] == UInt8(0x0D) and raw[i + 1] == UInt8(0x0A):
            status_eol = i
            break
    if status_eol < 0:
        fail_transport("http response has malformed status line")
        return HttpResponse(-1, "", List[UInt8]())

    var status_bytes = List[UInt8](capacity=status_eol)
    for i in range(status_eol):
        status_bytes.append(raw[i])
    var status = _parse_status_line(String(unsafe_from_utf8=Span(status_bytes)))

    var head_block = List[UInt8](capacity=header_end)
    for i in range(header_end - 4):
        head_block.append(raw[i])
    var head_str = String(unsafe_from_utf8=Span(head_block))

    var raw_body = List[UInt8]()
    for i in range(header_end, len(raw)):
        raw_body.append(raw[i])

    var te = _header_value(head_str, "transfer-encoding")
    var out_body: List[UInt8]
    if case .some(te_value) = te_value and case .some(chunked) = te_value.lower().find("chunked") and chunked  >= 0:
        out_body = _dechunk(raw_body)
    else:
        var cl = _header_value(head_str, "content-length")
        if cl:
            var n = atol(cl.value())
            if n < len(raw_body):
                var trimmed = List[UInt8](capacity=n)
                for i in range(n):
                    trimmed.append(raw_body[i])
                out_body = trimmed^
            else:
                out_body = raw_body^
        else:
            out_body = raw_body^

    return HttpResponse(status, head_str, out_body^)


# --------------------------------------------------------------------------- #
# Response parsing helpers                                                     #
# --------------------------------------------------------------------------- #


def _find_double_crlf(buf: List[UInt8]) -> Int:
    if len(buf) < 4:
        return -1
    for i in range(len(buf) - 3):
        if (
            buf[i] == UInt8(0x0D)
            and buf[i + 1] == UInt8(0x0A)
            and buf[i + 2] == UInt8(0x0D)
            and buf[i + 3] == UInt8(0x0A)
        ):
            return i + 4
    return -1


def _parse_status_line(line: String) raises -> Int:
    var sp1 = -1
    for i in range(line.byte_length()):
        if matches_at(line, i, " "):
            sp1 = i
            break
    if sp1 < 0:
        return -1
    var rest = (byte_str(line, sp1 + 1, line.byte_length()))
    var sp2 = -1
    for i in range(rest.byte_length()):
        if matches_at(rest, i, " "):
            sp2 = i
            break
    var code_str: String
    if sp2 < 0:
        code_str = rest^
    else:
        code_str = (byte_str(rest, 0, sp2))
    return atol(code_str)


def _header_value(headers: String, name_lower: String) -> Optional[String]:
    var i = 0
    while i < headers.byte_length():
        var eol = -1
        for j in range(i, headers.byte_length() - 1):
            if matches_at(headers, j, "\r") and matches_at(headers, j + 1, "\n"):
                eol = j
                break
        if eol < 0:
            eol = headers.byte_length()
        var line = (byte_str(headers, i, eol))
        var colon = -1
        for j in range(line.byte_length()):
            if matches_at(line, j, ":"):
                colon = j
                break
        if colon > 0:
            var key = (byte_str(line, 0, colon)).lower()
            if key == name_lower:
                var v = (byte_str(line, colon + 1, line.byte_length()))
                var start = 0
                while start < v.byte_length() and matches_at(v, start, " "):
                    start += 1
                return Optional((byte_str(v, start, v.byte_length())))
        i = eol + 2
    return None


def _dechunk(raw: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    var i = 0
    var n = len(raw)
    while i < n:
        # Read the chunk-size line (hex), up to CRLF.
        var line_end = i
        while line_end + 1 < n and not (
            raw[line_end] == UInt8(0x0D) and raw[line_end + 1] == UInt8(0x0A)
        ):
            line_end += 1
        var size_bytes = List[UInt8](capacity=line_end - i)
        for j in range(i, line_end):
            # Stop at an optional chunk extension (`;`).
            if raw[j] == UInt8(0x3B):
                break
            size_bytes.append(raw[j])
        var size = _hex_to_int(String(unsafe_from_utf8=Span(size_bytes)))
        i = line_end + 2  # past CRLF
        if size <= 0:
            break
        var end = i + size
        if end > n:
            end = n
        for j in range(i, end):
            out.append(raw[j])
        i = end + 2  # past chunk data CRLF
    return out^


def _hex_to_int(s: String) -> Int:
    var value = 0
    for i in range(s.byte_length()):
        var c = byte_str(s, i, i + 1)
        if c >= "0" and c <= "9":
            value = value * 16 + (ord(c) - ord("0"))
        elif c >= "a" and c <= "f":
            value = value * 16 + (ord(c) - ord("a") + 10)
        elif c >= "A" and c <= "F":
            value = value * 16 + (ord(c) - ord("A") + 10)
        else:
            break
    return value
