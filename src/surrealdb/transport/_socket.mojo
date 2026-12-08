from std.ffi import external_call
from std.sys.info import CompilationTarget
from std.memory import Pointer

from ..errors import fail_connection
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


comptime _AF_INET: Int32 = 2
comptime _SOCK_STREAM: Int32 = 1
comptime _SOL_SOCKET_LINUX: Int32 = 1
comptime _SOL_SOCKET_MACOS: Int32 = 0xFFFF
comptime _SO_RCVTIMEO_LINUX: Int32 = 20
comptime _SO_RCVTIMEO_MACOS: Int32 = 0x1006
comptime _SO_SNDTIMEO_LINUX: Int32 = 21
comptime _SO_SNDTIMEO_MACOS: Int32 = 0x1005


def _parse_ipv4(host: String) raises -> Optional[Tuple[UInt8, UInt8, UInt8, UInt8]]:
    var parts = List[String]()
    var cur = String("")
    for i in range(host.byte_length()):
        var c = (byte_str(host, i, i + 1))
        if c == ".":
            parts.append(cur^)
            cur = String("")
        elif c >= "0" and c <= "9":
            cur += c
        else:
            return None
    parts.append(cur^)

    if len(parts) != 4:
        return None

    var bytes = List[UInt8](capacity=4)
    for i in range(4):
        var p = parts[i]
        if p.byte_length() == 0 or p.byte_length() > 3:
            return None
        var n = atol(p)
        if n < 0 or n > 255:
            return None
        bytes.append(UInt8(n))

    return Optional(Tuple(bytes[0], bytes[1], bytes[2], bytes[3]))


def _resolve_ipv4(host: String) raises -> Tuple[UInt8, UInt8, UInt8, UInt8]:
    if host == "localhost":
        return Tuple(UInt8(127), UInt8(0), UInt8(0), UInt8(1))

    var literal = _parse_ipv4(host)
    if literal:
        return literal.value()

    var host_c = host
    var hp = host_c.as_c_string_span().ptr()

    var result_addr: Int = 0
    var null_ptr1 = 0
    var null_ptr2 = 0
    var rc = external_call["getaddrinfo", Int32](
        hp,
        null_ptr1,
        null_ptr2,
        Pointer(to=result_addr),
    )
    if rc != 0 or result_addr == 0:
        fail_connection("dns resolution failed for host: " + host)

    # addrinfo layout differs: Linux puts ai_addr at offset 24, macOS puts
    # ai_canonname there and pushes ai_addr to 32.
    var ai_addr_offset = 24
    comptime if CompilationTarget.is_macos():
        ai_addr_offset = 32

    var node_addr = result_addr
    while node_addr != 0:
        var node_anchor: Int = 0
        var node = Pointer(to=node_anchor).unsafe_bitcast[UInt8]().unsafe_offset(
            node_addr - Int(Pointer(to=node_anchor))
        )
        var family = Int(node.unsafe_bitcast[Int32]()[unsafe_offset=1])  # ai_family
        if family == Int(_AF_INET):
            var addr_word_anchor: Int = 0
            var addr_word_ptr = node.unsafe_offset(ai_addr_offset)
            var addr_word = addr_word_ptr.unsafe_bitcast[Int]()[unsafe_offset=0]
            if addr_word != 0:
                var sa = Pointer(to=addr_word_anchor).unsafe_bitcast[UInt8]().unsafe_offset(
                    addr_word - Int(Pointer(to=addr_word_anchor))
                )
                var b0 = sa[unsafe_offset=4]
                var b1 = sa[unsafe_offset=5]
                var b2 = sa[unsafe_offset=6]
                var b3 = sa[unsafe_offset=7]
                _ = external_call["freeaddrinfo", NoneType](result_addr)
                return Tuple(b0, b1, b2, b3)
        var next_word = node.unsafe_offset(40).unsafe_bitcast[Int]()[unsafe_offset=0]  # ai_next
        node_addr = next_word

    if result_addr != 0:
        _ = external_call["freeaddrinfo", NoneType](result_addr)
    fail_connection("no IPv4 address found for host: " + host)
    return Tuple(UInt8(0), UInt8(0), UInt8(0), UInt8(0))


def _build_sockaddr_in(
    ip: Tuple[UInt8, UInt8, UInt8, UInt8],
    port: UInt16,
) -> List[UInt8]:
    var buf = List[UInt8](capacity=16)
    for _ in range(16):
        buf.append(UInt8(0))

    # macOS: sin_len then sin_family (1 byte each). Linux: sin_family as LE u16.
    comptime if CompilationTarget.is_macos():
        buf[0] = UInt8(16)
        buf[1] = UInt8(2)
    else:
        buf[0] = UInt8(2)
        buf[1] = UInt8(0)

    buf[2] = UInt8((Int(port) >> 8) & 0xFF)  # network byte order
    buf[3] = UInt8(Int(port) & 0xFF)

    buf[4] = ip[0]
    buf[5] = ip[1]
    buf[6] = ip[2]
    buf[7] = ip[3]

    return buf^


def _set_timeout(fd: Int32, optname: Int32, seconds: Int):
    var sol_socket = _SOL_SOCKET_LINUX
    comptime if CompilationTarget.is_macos():
        sol_socket = _SOL_SOCKET_MACOS

    var tv = List[UInt8](capacity=16)
    for _ in range(16):
        tv.append(UInt8(0))
    var s = seconds
    for i in range(8):
        tv[i] = UInt8(s & 0xFF)
        s = s >> 8

    _ = external_call["setsockopt", Int32](
        fd, sol_socket, optname, tv.unsafe_ptr(), Int32(16)
    )


def tcp_connect_fd(host: String, port: UInt16, timeout_seconds: Int = 30) raises -> Int32:
    """Connect to host:port and return the raw fd. Caller owns it."""
    var fd = external_call["socket", Int32](_AF_INET, _SOCK_STREAM, Int32(0))
    if fd < 0:
        fail_connection("socket() failed")

    var ip = _resolve_ipv4(host)
    var sa = _build_sockaddr_in(ip, port)

    var rc = external_call["connect", Int32](
        fd, sa.unsafe_ptr(), Int32(16)
    )
    if rc != 0:
        _ = external_call["close", Int32](fd)
        fail_connection(
            "tcp connect failed to " + host + ":" + String(port)
        )

    if timeout_seconds > 0:
        var rcv = _SO_RCVTIMEO_LINUX
        var snd = _SO_SNDTIMEO_LINUX
        comptime if CompilationTarget.is_macos():
            rcv = _SO_RCVTIMEO_MACOS
            snd = _SO_SNDTIMEO_MACOS
        _set_timeout(fd, rcv, timeout_seconds)
        _set_timeout(fd, snd, timeout_seconds)

    return fd


def tcp_write_all(fd: Int32, data: Span[UInt8, _]) raises:
    var total = 0
    var n = len(data)
    while total < n:
        var sent = external_call["send", Int64](
            fd,
            data.unsafe_ptr().unsafe_offset(total),
            Int64(n - total),
            Int32(0),
        )
        if sent <= 0:
            fail_connection("tcp send failed")
        total += Int(sent)


def tcp_read_some(fd: Int32, mut buf: List[UInt8], max_bytes: Int) raises -> Int:
    """Returns 0 on EOF."""
    var tmp = List[UInt8](capacity=max_bytes)
    for _ in range(max_bytes):
        tmp.append(UInt8(0))
    var got = external_call["recv", Int64](
        fd, tmp.unsafe_ptr(), Int64(max_bytes), Int32(0)
    )
    if got < 0:
        fail_connection("tcp recv failed")
    var n = Int(got)
    for i in range(n):
        buf.append(tmp[i])
    return n


def tcp_close(fd: Int32):
    if fd >= 0:
        _ = external_call["close", Int32](fd)


struct TcpSocket(Movable):
    var fd: Int32

    def __init__(out self, host: String, port: UInt16, timeout_seconds: Int = 30) raises:
        self.fd = tcp_connect_fd(host, port, timeout_seconds=timeout_seconds)

    def write_all(mut self, data: Span[UInt8, _]) raises:
        tcp_write_all(self.fd, data)

    def read_some(mut self, mut buf: List[UInt8], max_bytes: Int) raises -> Int:
        return tcp_read_some(self.fd, buf, max_bytes)

    def close(mut self):
        tcp_close(self.fd)
        self.fd = Int32(-1)

    def __deinit__(deinit self):
        tcp_close(self.fd)
