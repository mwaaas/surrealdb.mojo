# TLS bindings against libssl/libcrypto. Gated behind `-D HTTPS=1` so a
# non-HTTPS build never references the OpenSSL symbols. Handles are
# passed around as Int because Mojo's dynamic call machinery rejects
# parametric pointer types; on 64-bit targets that matches the C ABI.

from std.ffi import external_call
from std.sys import is_defined
from std.memory import Pointer

from ..errors import fail_connection
from ._socket import TcpSocket


comptime HTTPS_BUILT: Bool = is_defined["HTTPS"]()


comptime _SSL_CTRL_SET_TLSEXT_HOSTNAME: Int32 = 55
comptime _TLSEXT_NAMETYPE_host_name: Int = 0
comptime _SSL_VERIFY_PEER: Int32 = 1


def tls_open_session(host: String, fd: Int32, insecure: Bool) raises -> Tuple[Int, Int]:
    """Returns (ctx, ssl). Raises if `-D HTTPS=1` wasn't set."""
    comptime if not HTTPS_BUILT:
        fail_connection(
            "https transport requires building with `-D HTTPS=1` and"
            " `-Xlinker -lssl -Xlinker -lcrypto`"
        )
        return Tuple(0, 0)

    comptime if HTTPS_BUILT:
        var method = external_call["TLS_client_method", Int]()
        if method == 0:
            fail_connection("TLS_client_method returned null")
        var ctx = external_call["SSL_CTX_new", Int](method)
        if ctx == 0:
            fail_connection("SSL_CTX_new failed")

        if not insecure:
            var rc = external_call["SSL_CTX_set_default_verify_paths", Int32](ctx)
            if rc != 1:
                _ = external_call["SSL_CTX_free", Int32](ctx)
                fail_connection("SSL_CTX_set_default_verify_paths failed")

        var verify_mode = _SSL_VERIFY_PEER
        if insecure:
            verify_mode = Int32(0)
        var null_cb: Int = 0
        _ = external_call["SSL_CTX_set_verify", Int32](
            ctx, verify_mode, null_cb
        )

        var ssl = external_call["SSL_new", Int](ctx)
        if ssl == 0:
            _ = external_call["SSL_CTX_free", Int32](ctx)
            fail_connection("SSL_new failed")

        var fd_rc = external_call["SSL_set_fd", Int32](ssl, fd)
        if fd_rc != 1:
            _ = external_call["SSL_free", Int32](ssl)
            _ = external_call["SSL_CTX_free", Int32](ctx)
            fail_connection("SSL_set_fd failed")

        # SNI for virtual hosts (SurrealDB Cloud, Cloudflare, etc.).
        var host_c = host
        var host_ptr = host_c.as_c_string_span().ptr()
        _ = external_call["SSL_ctrl", Int](
            ssl,
            _SSL_CTRL_SET_TLSEXT_HOSTNAME,
            _TLSEXT_NAMETYPE_host_name,
            host_ptr,
        )

        var hs_rc = external_call["SSL_connect", Int32](ssl)
        if hs_rc != 1:
            var err = external_call["SSL_get_error", Int32](ssl, hs_rc)
            _ = external_call["SSL_free", Int32](ssl)
            _ = external_call["SSL_CTX_free", Int32](ctx)
            fail_connection(
                "TLS handshake failed (SSL_get_error=" + String(err) + ")"
            )

        return Tuple(ctx, ssl)
    return Tuple(0, 0)


def tls_write_all(ssl: Int, data: Span[UInt8, _]) raises:
    comptime if not HTTPS_BUILT:
        fail_connection("https not built")
        return

    comptime if HTTPS_BUILT:
        var total = 0
        var n = len(data)
        while total < n:
            var sent = external_call["SSL_write", Int32](
                ssl,
                data.unsafe_ptr().unsafe_offset(total),
                Int32(n - total),
            )
            if sent <= 0:
                var err = external_call["SSL_get_error", Int32](ssl, sent)
                fail_connection(
                    "SSL_write failed (SSL_get_error=" + String(err) + ")"
                )
            total += Int(sent)


def tls_read_some(ssl: Int, mut buf: List[UInt8], max_bytes: Int) raises -> Int:
    comptime if not HTTPS_BUILT:
        fail_connection("https not built")
        return 0

    comptime if HTTPS_BUILT:
        var tmp = List[UInt8](capacity=max_bytes)
        for _ in range(max_bytes):
            tmp.append(UInt8(0))
        var got = external_call["SSL_read", Int32](
            ssl, tmp.unsafe_ptr(), Int32(max_bytes)
        )
        if got < 0:
            var err = external_call["SSL_get_error", Int32](ssl, got)
            # ZERO_RETURN and SYSCALL on a closed peer are clean EOFs.
            if err == 6 or err == 5:
                return 0
            fail_connection(
                "SSL_read failed (SSL_get_error=" + String(err) + ")"
            )
        var n = Int(got)
        for i in range(n):
            buf.append(tmp[i])
        return n
    return 0


def tls_close_session(ssl: Int, ctx: Int):
    comptime if HTTPS_BUILT:
        if ssl != 0:
            _ = external_call["SSL_shutdown", Int32](ssl)
            _ = external_call["SSL_free", Int32](ssl)
        if ctx != 0:
            _ = external_call["SSL_CTX_free", Int32](ctx)


struct TlsConnection(Movable):
    var ctx: Int
    var ssl: Int
    var socket: TcpSocket

    def __init__(
        out self,
        host: String,
        port: UInt16,
        timeout_seconds: Int = 30,
        insecure: Bool = False,
    ) raises:
        var sock = TcpSocket(host, port, timeout_seconds=timeout_seconds)
        var pair = tls_open_session(host, sock.fd, insecure)
        self.ctx = pair[0]
        self.ssl = pair[1]
        self.socket = sock^

    def write_all(mut self, data: Span[UInt8, _]) raises:
        tls_write_all(self.ssl, data)

    def read_some(mut self, mut buf: List[UInt8], max_bytes: Int) raises -> Int:
        return tls_read_some(self.ssl, buf, max_bytes)

    def close(mut self):
        tls_close_session(self.ssl, self.ctx)
        self.ssl = 0
        self.ctx = 0
        self.socket.close()

    def __deinit__(deinit self):
        tls_close_session(self.ssl, self.ctx)
