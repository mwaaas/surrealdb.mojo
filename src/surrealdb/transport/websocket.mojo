# WebSocket transport. Scope:
#  - HTTP/1.1 upgrade handshake (ws:// and wss://).
#  - FIN binary frames; control frames close/ping/pong.
#  - round_trip() correlates response by envelope `id`; frames with
#    `id: null` are queued as live notifications.
# wss:// requires the same `-D HTTPS=1` build flag as the HTTPS transport.

from std.collections import List, Optional

from ..errors import fail_connection, fail_unsupported_feature
from ..cbor.codec import CborCodec
from ._socket import (
    tcp_close,
    tcp_connect_fd,
    tcp_read_some,
    tcp_write_all,
)
from ._tls import (
    HTTPS_BUILT,
    tls_close_session,
    tls_open_session,
    tls_read_some,
    tls_write_all,
)
from ._ws_frame import (
    OPCODE_BINARY,
    OPCODE_CLOSE,
    OPCODE_PING,
    OPCODE_PONG,
    OPCODE_TEXT,
    build_client_frame,
    try_parse_frame,
)
from .engine_trait import EngineCapabilities
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


struct LiveNotificationRaw(Copyable, Movable):
    var query_id: String
    var action: String
    var record_raw: List[UInt8]

    def __init__(out self, query_id: String, action: String, var record_raw: List[UInt8]):
        self.query_id = query_id
        self.action = action
        self.record_raw = record_raw^


struct WebSocketTransport(Copyable, Movable):
    """Persistent connection. Lazy connect on first round_trip. Copyable
    because handles in the SDK clone the client by value; copies share
    the fd, which is fine for single-task use."""

    var endpoint: String
    var format: String
    var fd: Int32
    # Both 0 unless wss:// is in use, in which case I/O routes through
    # SSL_write / SSL_read.
    var tls_ssl: Int
    var tls_ctx: Int
    var tls_insecure: Bool
    var connected: Bool
    var pending_notifications: List[LiveNotificationRaw]
    var receive_buffer: List[UInt8]

    def __init__(
        out self,
        endpoint: String,
        format: String = "cbor",
        tls_insecure: Bool = False,
    ):
        self.endpoint = endpoint
        self.format = format
        self.fd = Int32(-1)
        self.tls_ssl = 0
        self.tls_ctx = 0
        self.tls_insecure = tls_insecure
        self.connected = False
        self.pending_notifications = List[LiveNotificationRaw]()
        self.receive_buffer = List[UInt8]()

    # ----- engine API ----------------------------------------------------

    def connect(mut self) raises:
        if self.connected:
            return
        if self.endpoint.byte_length() == 0:
            fail_connection("websocket endpoint is empty")

        var is_tls = False
        var rest: String
        var default_port = UInt16(80)
        if self.endpoint.startswith("wss://"):
            is_tls = True
            default_port = UInt16(443)
            rest = byte_str(self.endpoint, 6, self.endpoint.byte_length())
            comptime if not HTTPS_BUILT:
                fail_connection(
                    "wss:// transport requires building with `-D HTTPS=1`"
                    " and `-Xlinker -lssl -Xlinker -lcrypto`"
                )
        elif self.endpoint.startswith("ws://"):
            rest = byte_str(self.endpoint, 5, self.endpoint.byte_length())
        else:
            fail_connection("unsupported websocket scheme: " + self.endpoint)
            rest = String("")

        # Extract host:port and path.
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
                fail_connection("invalid ws port")
            port = UInt16(p)

        self.fd = tcp_connect_fd(host, port, timeout_seconds=30)
        if is_tls:
            comptime if HTTPS_BUILT:
                var pair = tls_open_session(host, self.fd, self.tls_insecure)
                self.tls_ctx = pair[0]
                self.tls_ssl = pair[1]
        self._handshake(host, port, path)
        self.connected = True

    def round_trip(mut self, payload: List[UInt8]) raises -> List[UInt8]:
        if not self.connected:
            self.connect()

        var request_id = self._peek_request_id(payload)

        var frame = build_client_frame(OPCODE_BINARY, payload)
        self._raw_write(Span(frame))

        while True:
            var got = self._recv_frame()
            var opcode = got[0]
            var body = got[1].copy()

            if opcode == OPCODE_PING:
                var pong = build_client_frame(OPCODE_PONG, body.copy())
                self._raw_write(Span(pong))
                continue

            if opcode == OPCODE_PONG:
                continue

            if opcode == OPCODE_CLOSE:
                self.connected = False
                if self.tls_ssl != 0:
                    tls_close_session(self.tls_ssl, self.tls_ctx)
                    self.tls_ssl = 0
                    self.tls_ctx = 0
                tcp_close(self.fd)
                self.fd = Int32(-1)
                fail_connection("websocket peer sent close frame")

            if opcode == OPCODE_BINARY or opcode == OPCODE_TEXT:
                var body_id = self._envelope_id(body)
                if body_id and body_id.value() == request_id:
                    return body^
                if self._is_notification(body):
                    self._queue_notification(body^)
                    continue
                # Unmatched non-notification: return it rather than block
                # waiting for an id that may never come.
                return body^

    def close(mut self):
        if self.fd >= 0:
            try:
                var close_frame = build_client_frame(OPCODE_CLOSE, List[UInt8]())
                self._raw_write(Span(close_frame))
            except:
                pass
            if self.tls_ssl != 0:
                tls_close_session(self.tls_ssl, self.tls_ctx)
                self.tls_ssl = 0
                self.tls_ctx = 0
            tcp_close(self.fd)
            self.fd = Int32(-1)
        self.connected = False

    def is_connected(self) -> Bool:
        return self.connected

    def capabilities(self) -> EngineCapabilities:
        return EngineCapabilities.websocket()

    # ----- live notifications -------------------------------------------

    def pop_notification(mut self, query_id: String) -> Optional[LiveNotificationRaw]:
        for i in range(len(self.pending_notifications)):
            if self.pending_notifications[i].query_id == query_id:
                var notif = self.pending_notifications[i].copy()
                var remaining = List[LiveNotificationRaw]()
                for j in range(len(self.pending_notifications)):
                    if j != i:
                        remaining.append(self.pending_notifications[j].copy())
                self.pending_notifications = remaining^
                return Optional(notif^)
        return None

    def pop_any_notification(mut self) -> Optional[LiveNotificationRaw]:
        if len(self.pending_notifications) == 0:
            return None
        var notif = self.pending_notifications[0].copy()
        var remaining = List[LiveNotificationRaw]()
        for i in range(1, len(self.pending_notifications)):
            remaining.append(self.pending_notifications[i].copy())
        self.pending_notifications = remaining^
        return Optional(notif^)

    # ----- internals -----------------------------------------------------

    def _raw_write(mut self, data: Span[UInt8, _]) raises:
        comptime if HTTPS_BUILT:
            if self.tls_ssl != 0:
                tls_write_all(self.tls_ssl, data)
                return
        tcp_write_all(self.fd, data)

    def _raw_read(mut self, mut buf: List[UInt8], max_bytes: Int) raises -> Int:
        comptime if HTTPS_BUILT:
            if self.tls_ssl != 0:
                return tls_read_some(self.tls_ssl, buf, max_bytes)
        return tcp_read_some(self.fd, buf, max_bytes)

    def _handshake(mut self, host: String, port: UInt16, path: String) raises:
        var req = String("GET ") + path + " HTTP/1.1\r\n"
        req += "Host: " + host + ":" + String(port) + "\r\n"
        req += "Upgrade: websocket\r\n"
        req += "Connection: Upgrade\r\n"
        req += "Sec-WebSocket-Version: 13\r\n"
        req += "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        if self.format == "json":
            req += "Sec-WebSocket-Protocol: json\r\n"
        else:
            req += "Sec-WebSocket-Protocol: cbor\r\n"
        req += "\r\n"
        self._raw_write(Span(req.as_bytes()))

        # Drain until CRLFCRLF; any trailing bytes are the start of the
        # first WS frame and get pushed into receive_buffer below.
        var raw = List[UInt8]()
        var header_end = -1
        while header_end < 0:
            var got = self._raw_read(raw, 4096)
            if got == 0:
                fail_connection("websocket handshake: peer closed")
            for i in range(len(raw) - 3):
                if (
                    raw[i] == UInt8(0x0D)
                    and raw[i + 1] == UInt8(0x0A)
                    and raw[i + 2] == UInt8(0x0D)
                    and raw[i + 3] == UInt8(0x0A)
                ):
                    header_end = i + 4
                    break

        var status_eol = -1
        for i in range(header_end):
            if raw[i] == UInt8(0x0D):
                status_eol = i
                break
        if status_eol < 0:
            fail_connection("websocket handshake: malformed status line")
        var status_line_bytes = List[UInt8](capacity=status_eol)
        for i in range(status_eol):
            status_line_bytes.append(raw[i])
        var status_line = String(unsafe_from_utf8=Span(status_line_bytes))
        if case .some(status_101) = status_line.find("101"):
            if status_101 < 0:
                fail_connection(
                    "websocket handshake failed: " + status_line
                )

        for i in range(header_end, len(raw)):
            self.receive_buffer.append(raw[i])

    def _recv_frame(mut self) raises -> Tuple[UInt8, List[UInt8]]:
        while True:
            var parsed = try_parse_frame(self.receive_buffer)
            if parsed:
                var frame = parsed.value().copy()
                var remaining = List[UInt8]()
                for i in range(frame.bytes_consumed, len(self.receive_buffer)):
                    remaining.append(self.receive_buffer[i])
                self.receive_buffer = remaining^
                return Tuple(frame.opcode, frame.payload.copy())

            # Read into a local to sidestep Mojo's alias checker; copying
            # into receive_buffer afterwards keeps it happy.
            var chunk = List[UInt8]()
            var got = self._raw_read(chunk, 4096)
            if got == 0:
                fail_connection("websocket: peer closed mid-frame")
            for i in range(got):
                self.receive_buffer.append(chunk[i])

    # ----- envelope inspection (format-aware) ---------------------------

    def _peek_request_id(self, payload: List[UInt8]) -> String:
        # The SDK writes `id` first; the parser is non-tolerant by design.
        if self.format == "json":
            return _json_first_id(payload)
        return _cbor_first_id(payload)

    def _envelope_id(self, payload: List[UInt8]) -> Optional[String]:
        if self.format == "json":
            return _json_envelope_id(payload)
        return _cbor_envelope_id(payload)

    def _is_notification(self, payload: List[UInt8]) -> Bool:
        if self.format == "json":
            return _json_is_notification(payload)
        return _cbor_is_notification(payload)

    def _queue_notification(mut self, var payload: List[UInt8]):
        if self.format == "json":
            var notif = _json_parse_notification(payload)
            if notif:
                self.pending_notifications.append(notif.value().copy())
        else:
            var codec = CborCodec()
            var parsed = codec.decode_live_notification(payload)
            if parsed:
                var triple = parsed.value().copy()
                self.pending_notifications.append(
                    LiveNotificationRaw(
                        query_id=triple[0],
                        action=triple[1],
                        record_raw=triple[2].copy(),
                    )
                )


# ----- format-specific envelope helpers -----------------------------------


def _cbor_first_id(payload: List[UInt8]) -> String:
    """Returns "" if the payload isn't a well-formed map; round_trip
    falls through to the first response in that case."""
    var codec = CborCodec()
    var head = codec._read_head(payload, 0)
    if head[0] != 5:
        return ""
    var pairs = head[2]
    var cursor = head[3]
    for _ in range(pairs):
        var key_start = cursor
        cursor = codec._item_end(payload, key_start)
        if cursor <= key_start:
            return ""
        var key = codec._decode_text_item(payload, key_start)
        var val_start = cursor
        cursor = codec._item_end(payload, val_start)
        if key == "id":
            return codec._decode_text_item(payload, val_start)
    return ""


def _cbor_envelope_id(payload: List[UInt8]) -> Optional[String]:
    """None when `id` is absent or null (the live-notification marker)."""
    if len(payload) == 0:
        return None
    var codec = CborCodec()
    var head = codec._read_head(payload, 0)
    if head[0] != 5:
        return None
    var pairs = head[2]
    var cursor = head[3]
    for _ in range(pairs):
        var key_start = cursor
        cursor = codec._item_end(payload, key_start)
        if cursor <= key_start:
            return None
        var key = codec._decode_text_item(payload, key_start)
        var val_start = cursor
        cursor = codec._item_end(payload, val_start)
        if key == "id":
            if val_start < len(payload) and payload[val_start] == UInt8(0xF6):
                return None  # CBOR null
            return Optional(codec._decode_text_item(payload, val_start))
    return None


def _cbor_is_notification(payload: List[UInt8]) -> Bool:
    var id = _cbor_envelope_id(payload)
    return not id


def _json_first_id(payload: List[UInt8]) -> String:
    var s = String(unsafe_from_utf8=Span(payload))
    var p = s.find('"id":')
    
    if p and p.value() < 0:
        return ""
    var i = p.value() + 5
    while i < s.byte_length() and (matches_at(s, i, " ") or matches_at(s, i, "\t")):
        i += 1
    if i >= s.byte_length() or not matches_at(s, i, '"'):
        return ""
    i += 1
    var out = String("")
    while i < s.byte_length() and not matches_at(s, i, '"'):
        out += byte_str(s, i, i + 1)
        i += 1
    return out^


def _json_envelope_id(payload: List[UInt8]) -> Optional[String]:
    var s = String(unsafe_from_utf8=Span(payload))
    var p = s.find('"id":')
    if case .some(p_value) = p:
        if p_value < 0:
            return None
    var i = p.value() + 5
    while i < s.byte_length() and (matches_at(s, i, " ") or matches_at(s, i, "\t")):
        i += 1
    if i + 4 <= s.byte_length() and matches_at(s, i, "null"):
        return None
    if i >= s.byte_length() or not matches_at(s, i, '"'):
        return None
    i += 1
    var out = String("")
    while i < s.byte_length() and not matches_at(s, i, '"'):
        out += byte_str(s, i, i + 1)
        i += 1
    return Optional(out^)


def _json_is_notification(payload: List[UInt8]) -> Bool:
    var s = String(unsafe_from_utf8=Span(payload))
    if s.find('"id":null'):
        return True
    return False


def _json_parse_notification(payload: List[UInt8]) -> Optional[LiveNotificationRaw]:
    # SurrealDB notification shape:
    #   {"id":null,"result":{"id":<query>,"action":"CREATE","result":{...}}}
    # Pulls query id and action; record_raw is the whole payload.
    var s = String(unsafe_from_utf8=Span(payload))
    var result_pos = s.find('"result":')
    if result_pos and  result_pos.value() < 0:
        return None
    var result_pos_value  = result_pos.value()
    var query_id = _extract_string_field(s, result_pos_value, "id") 
    var action = _extract_string_field(s, result_pos_value, "action")
    if action.byte_length() == 0:
        action = "UPDATE"
    return Optional(LiveNotificationRaw(
        query_id=query_id, action=action, record_raw=payload.copy()
    ))


def _extract_string_field(s: String, start: Int, field: String) -> String:
    var needle = String('"') + field + '":"'
    var p = s.find(needle, start)
    if p and p.value() < 0:
        return ""
    var i = p.value() + needle.byte_length()
    var out = String("")
    while i < s.byte_length() and not matches_at(s, i, '"'):
        out += byte_str(s, i, i + 1)
        i += 1
    return out^
