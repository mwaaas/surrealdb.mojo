from std.collections import List, Optional

from ..errors import fail_connection, fail_protocol
from ._socket import TcpSocket
from ._tls import TlsConnection, HTTPS_BUILT 
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


struct HttpUrl(Copyable, Movable):
    var scheme: String
    var host: String
    var port: UInt16
    var path: String

    def __init__(out self, scheme: String, host: String, port: UInt16, path: String):
        self.scheme = scheme
        self.host = host
        self.port = port
        self.path = path


def parse_http_url(url: String) raises -> HttpUrl:
    """Both schemes parse on every build; the HTTPS-not-built error is
    raised later in `http_post_cbor` for a clearer message."""
    var rest: String
    var scheme: String
    var default_port: UInt16
    if url.startswith("http://"):
        scheme = "http"
        rest = (byte_str(url, 7, url.byte_length()))
        default_port = UInt16(80)
    elif url.startswith("https://"):
        scheme = "https"
        rest = (byte_str(url, 8, url.byte_length()))
        default_port = UInt16(443)
    else:
        fail_connection("unsupported url scheme (expected http:// or https://): " + url)
        return HttpUrl("", "", UInt16(0), "")

    var slash = -1
    for i in range(rest.byte_length()):
        if matches_at(rest, i, "/"):
            slash = i
            break

    var hostport: String
    var path: String
    if slash < 0:
        hostport = rest^
        path = "/"
    else:
        hostport = (byte_str(rest, 0, slash))
        path = (byte_str(rest, slash, rest.byte_length()))

    var colon = -1
    for i in range(hostport.byte_length()):
        if matches_at(hostport, i, ":"):
            colon = i
            break

    var host: String
    var port: UInt16
    if colon < 0:
        host = hostport^
        port = default_port
    else:
        host = (byte_str(hostport, 0, colon))
        var p = atol((byte_str(hostport, colon + 1, hostport.byte_length())))
        if p <= 0 or p > 65535:
            fail_connection("invalid http port: " + String(p))
            return HttpUrl("", "", UInt16(0), "")
        port = UInt16(p)

    return HttpUrl(scheme, host, port, path)




def _find_double_crlf(buf: List[UInt8]) -> Int:
    """Return the index after the first \\r\\n\\r\\n, or -1 if not present."""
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
    # `HTTP/1.x <status> <reason>` -> status, or -1 on garbage.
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
    """`name_lower` must already be lowercase."""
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


def _build_request_head(
    url: HttpUrl,
    body_len: Int,
    auth_header: Optional[String],
    namespace: Optional[String],
    database: Optional[String],
    content_type: String,
) -> String:
    var head = String("POST ") + url.path + " HTTP/1.1\r\n"
    head += "Host: " + url.host + ":" + String(url.port) + "\r\n"
    head += "Content-Type: " + content_type + "\r\n"
    head += "Accept: " + content_type + "\r\n"
    head += "Content-Length: " + String(body_len) + "\r\n"
    head += "Connection: close\r\n"
    if auth_header:
        head += "Authorization: " + auth_header.value() + "\r\n"
    if namespace:
        head += "Surreal-NS: " + namespace.value() + "\r\n"
    if database:
        head += "Surreal-DB: " + database.value() + "\r\n"
    head += "\r\n"
    return head^


def _drive_tcp(
    url: HttpUrl,
    head: String,
    body: List[UInt8],
    timeout_s: Int,
) raises -> List[UInt8]:
    var sock = TcpSocket(url.host, url.port, timeout_seconds=timeout_s)
    sock.write_all(Span(head.as_bytes()))
    sock.write_all(Span(body))

    var raw = List[UInt8]()
    var header_end = -1
    var content_length = -1
    while True:
        var got = sock.read_some(raw, 4096)
        if got == 0:
            break

        if header_end < 0:
            header_end = _find_double_crlf(raw)
            if header_end > 0:
                var head_block = List[UInt8](capacity=header_end)
                for i in range(header_end - 4):
                    head_block.append(raw[i])
                var head_str = String(unsafe_from_utf8=Span(head_block))
                var cl = _header_value(head_str, "content-length")
                if cl:
                    content_length = atol(cl.value())

        if header_end >= 0 and content_length >= 0:
            if len(raw) >= header_end + content_length:
                break

    sock.close()
    return raw^


def _drive_tls(
    url: HttpUrl,
    head: String,
    body: List[UInt8],
    timeout_s: Int,
    tls_insecure: Bool,
) raises -> List[UInt8]:
    comptime if not HTTPS_BUILT:
        fail_connection(
            "https transport requires building with `-D HTTPS=1` and"
            " `-Xlinker -lssl -Xlinker -lcrypto`"
        )
        return List[UInt8]()

    comptime if HTTPS_BUILT:
        var conn = TlsConnection(
            url.host,
            url.port,
            timeout_seconds=timeout_s,
            insecure=tls_insecure,
        )
        conn.write_all(Span(head.as_bytes()))
        conn.write_all(Span(body))

        var raw = List[UInt8]()
        var header_end = -1
        var content_length = -1
        while True:
            var got = conn.read_some(raw, 4096)
            if got == 0:
                break

            if header_end < 0:
                header_end = _find_double_crlf(raw)
                if header_end > 0:
                    var head_block = List[UInt8](capacity=header_end)
                    for i in range(header_end - 4):
                        head_block.append(raw[i])
                    var head_str = String(unsafe_from_utf8=Span(head_block))
                    var cl = _header_value(head_str, "content-length")
                    if cl:
                        content_length = atol(cl.value())

            if header_end >= 0 and content_length >= 0:
                if len(raw) >= header_end + content_length:
                    break

        conn.close()
        return raw^

    return List[UInt8]()


def http_post_cbor(
    url: HttpUrl,
    body: List[UInt8],
    auth_header: Optional[String],
    namespace: Optional[String],
    database: Optional[String],
    timeout_ms: Int,
    tls_insecure: Bool = False,
    content_type: String = "application/cbor",
) raises -> Tuple[Int, List[UInt8]]:
    """Connection: close + Content-Length framing only. No chunked encoding."""
    var timeout_s = timeout_ms // 1000
    if timeout_s < 1:
        timeout_s = 1

    var head = _build_request_head(
        url, len(body), auth_header, namespace, database, content_type
    )

    var raw: List[UInt8]
    if url.scheme == "https":
        raw = _drive_tls(url, head, body, timeout_s, tls_insecure)
    else:
        raw = _drive_tcp(url, head, body, timeout_s)

    var header_end = _find_double_crlf(raw)
    if header_end < 0:
        fail_protocol("http response has no header terminator")
        return Tuple(-1, List[UInt8]())

    var status_eol = -1
    for i in range(header_end - 4):
        if raw[i] == UInt8(0x0D) and raw[i + 1] == UInt8(0x0A):
            status_eol = i
            break
    if status_eol < 0:
        fail_protocol("http response has malformed status line")
        return Tuple(-1, List[UInt8]())

    var status_bytes = List[UInt8](capacity=status_eol)
    for i in range(status_eol):
        status_bytes.append(raw[i])
    var status = _parse_status_line(String(unsafe_from_utf8=Span(status_bytes)))

    var head_block = List[UInt8](capacity=header_end)
    for i in range(header_end - 4):
        head_block.append(raw[i])
    var head_str = String(unsafe_from_utf8=Span(head_block))
    var cl = _header_value(head_str, "content-length")
    var content_length = -1
    if cl:
        content_length = atol(cl.value())

    var body_out = List[UInt8]()
    if content_length >= 0:
        var end = header_end + content_length
        if end > len(raw):
            end = len(raw)
        for i in range(header_end, end):
            body_out.append(raw[i])
    else:
        for i in range(header_end, len(raw)):
            body_out.append(raw[i])

    return Tuple(status, body_out^)
