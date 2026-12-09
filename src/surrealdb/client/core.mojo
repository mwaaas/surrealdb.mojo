from std.collections import List, Optional

from ..cbor import CborCodec
from ..json import JsonCodec
from ..errors import fail_connection, fail_unsupported_feature
from ..query import (
    BoundQuery,
    DeleteBuilder,
    InsertBuilder,
    LiveBuilder,
    MutateBuilder,
    Output,
    QueryExecutor,
    RelateBuilder,
    RunBuilder,
    SelectBuilder,
    auth_query,
    kill_query,
)
from ..value import SurrealValue
from ..rpc import FeatureFlag, RequestBuilder
from ..types import ClientOptions, ConnectOptions, QueryResultChunk, RpcRequest, RpcResponse
from ..transport import ActiveEngine, EngineCapabilities, EngineType, HttpTransport, WebSocketTransport
from ..transport.websocket import LiveNotificationRaw
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


struct AsyncSurrealClient(Copyable, Movable, Deinitable, QueryExecutor):
    var endpoint: Optional[String]
    var connected: Bool

    var options: ClientOptions
    var request_builder: RequestBuilder
    # Both codecs live on the client; `format` picks which one runs.
    var cbor: CborCodec
    var json: JsonCodec
    var format: String

    var namespace: Optional[String]
    var database: Optional[String]
    var access_token: Optional[String]
    var tls_insecure: Bool

    var active_engine: Optional[ActiveEngine]

    def __init__(out self, options: Optional[ClientOptions] = None):
        self.endpoint = None
        self.connected = False

        if options:
            self.options = options.value().copy()
        else:
            self.options = ClientOptions()

        self.request_builder = RequestBuilder()
        self.cbor = CborCodec()
        self.json = JsonCodec()
        self.format = "cbor"

        self.namespace = None
        self.database = None
        self.access_token = None
        self.tls_insecure = False
        self.active_engine = None

    def connect(
        mut self,
        endpoint: String,
        connect_options: Optional[ConnectOptions] = None,
    ) -> Bool:
        self.endpoint = Optional(endpoint)

        if connect_options:
            var opts = connect_options.value().copy()
            self.namespace = opts.namespace
            self.database = opts.database
            self.access_token = opts.access_token
            self.tls_insecure = opts.tls_insecure
            self.format = opts.format
            self.request_builder = RequestBuilder(format=opts.format)

        self.active_engine = Optional(self._build_engine(endpoint))
        self.connected = True
        return True

    def close(mut self):
        if self.active_engine:
            self.active_engine.value().close()
        self.connected = False

    def is_connected(self) -> Bool:
        return self.connected

    def capabilities(self) -> EngineCapabilities:
        if self.active_engine:
            return self.active_engine.value().capabilities()
        return EngineCapabilities()

    def is_feature_supported(self, feature: String) -> Bool:
        var caps = self.capabilities()
        if feature == FeatureFlag.LIVE:
            return caps.live_queries
        if feature == FeatureFlag.SESSIONS:
            return caps.sessions
        if feature == FeatureFlag.TRANSACTIONS:
            return caps.transactions
        if feature == FeatureFlag.REFRESH_TOKENS:
            return caps.refresh_tokens
        if feature == FeatureFlag.API:
            return caps.api_rpc
        return False

    def health(mut self) raises:
        _ = self._send(self.request_builder.health())

    def version(mut self) raises -> RpcResponse:
        return self._send(self.request_builder.version())

    def use(
        mut self,
        namespace: String,
        database: String,
        session: Optional[String] = None,
    ) raises:
        self.namespace = Optional(namespace)
        self.database = Optional(database)
        var req = self.request_builder.use_ns_db(namespace, database, session=session)
        _ = self._send(req)

    def query(
        mut self,
        query: String,
        bindings_json: String = "{}",
        session: Optional[String] = None,
        txn: Optional[String] = None,
    ) raises -> RpcResponse:
        var req = self.request_builder.query(query, bindings_json, session=session, txn=txn)
        return self._send(req)

    def run_bound(
        mut self,
        bound: BoundQuery,
        session: Optional[String] = None,
        txn: Optional[String] = None,
    ) raises -> RpcResponse:
        """`QueryExecutor`. Bindings travel as a real object, so the server
        does the substitution."""
        var request = self.request_builder.query_bound(bound, session=session, txn=txn)
        return self._send(request)

    def query_chunk(
        mut self,
        query: String,
        bindings_json: String = "{}",
        session: Optional[String] = None,
        txn: Optional[String] = None,
    ) raises -> QueryResultChunk:
        var res = self.query(query, bindings_json, session=session, txn=txn)
        return QueryResultChunk(0, "OK", res.result_raw.copy())

    # --- Data operations -------------------------------------------------
    #
    # Each returns a builder; `.run()` sends it, `.compile()` shows the exact
    # SurrealQL. Values are bound, never concatenated, so a target such as
    # `user; DELETE user` stays a table name.

    def select(mut self, var target: SurrealValue) -> SelectBuilder[Self]:
        return SelectBuilder[Self](self.copy(), target^)

    def select_table(mut self, table: String) -> SelectBuilder[Self]:
        return self.select(SurrealValue.table(table))

    def create(mut self, var target: SurrealValue) -> MutateBuilder[Self]:
        return MutateBuilder[Self](self.copy(), "CREATE", target^)

    def create_table(mut self, table: String) -> MutateBuilder[Self]:
        return self.create(SurrealValue.table(table))

    def update(mut self, var target: SurrealValue) -> MutateBuilder[Self]:
        return MutateBuilder[Self](self.copy(), "UPDATE", target^)

    def upsert(mut self, var target: SurrealValue) -> MutateBuilder[Self]:
        return MutateBuilder[Self](self.copy(), "UPSERT", target^)

    def delete(mut self, var target: SurrealValue) -> DeleteBuilder[Self]:
        return DeleteBuilder[Self](self.copy(), target^)

    def insert(
        mut self, table: Optional[String], var data: SurrealValue
    ) -> InsertBuilder[Self]:
        return InsertBuilder[Self](self.copy(), table, data^)

    def insert_into(mut self, table: String, var data: SurrealValue) -> InsertBuilder[Self]:
        return self.insert(Optional(table), data^)

    def relate(
        mut self,
        var from_value: SurrealValue,
        var edge: SurrealValue,
        var to_value: SurrealValue,
    ) -> RelateBuilder[Self]:
        """`RELATE`."""
        return RelateBuilder[Self](self.copy(), from_value^, edge^, to_value^)

    def run(mut self, name: String, var args: List[SurrealValue]) -> RunBuilder[Self]:
        return RunBuilder[Self](self.copy(), name, args^)

    def live(mut self, var target: SurrealValue) -> LiveBuilder[Self]:
        return LiveBuilder[Self](self.copy(), target^)

    def live_table(mut self, table: String) -> LiveBuilder[Self]:
        return self.live(SurrealValue.table(table))

    def auth(
        mut self, session: Optional[String] = None
    ) raises -> RpcResponse:
        """The authenticated record. Compiles to `SELECT * FROM ONLY $auth`."""
        return self.run_bound(auth_query(), session, None)

    # --- Session variables ---

    def set(
        mut self,
        name: String,
        var value_cbor: List[UInt8],
        session: Optional[String] = None,
    ) raises:
        _ = self._send(self.request_builder.let_var(name, value_cbor^, session=session))

    def set_string(
        mut self,
        name: String,
        value: String,
        session: Optional[String] = None,
    ) raises:
        self.set(name, self.cbor.encode_text(value), session=session)

    def set_int(
        mut self,
        name: String,
        value: Int,
        session: Optional[String] = None,
    ) raises:
        self.set(name, self.cbor.encode_int(value), session=session)

    def set_bool(
        mut self,
        name: String,
        value: Bool,
        session: Optional[String] = None,
    ) raises:
        self.set(name, self.cbor.encode_bool(value), session=session)

    def unset(
        mut self,
        name: String,
        session: Optional[String] = None,
    ) raises:
        _ = self._send(self.request_builder.unset_var(name, session=session))

    # --- Function invocation ---

    def call(
        mut self,
        fn_name: String,
        var args: List[List[UInt8]],
        session: Optional[String] = None,
        txn: Optional[String] = None,
    ) raises -> RpcResponse:
        return self._send(self.request_builder.run_fn(fn_name, args^, session=session, txn=txn))

    # --- Auth methods ---

    def signin(
        mut self,
        var credentials_cbor: List[UInt8],
        session: Optional[String] = None,
    ) raises -> RpcResponse:
        var resp = self._send(self.request_builder.signin(credentials_cbor^, session=session))
        if resp.is_ok() and resp.result:
            self.access_token = resp.result
        return resp^

    def signup(
        mut self,
        var credentials_cbor: List[UInt8],
        session: Optional[String] = None,
    ) raises -> RpcResponse:
        return self._send(self.request_builder.signup(credentials_cbor^, session=session))

    def authenticate(
        mut self,
        token: String,
        session: Optional[String] = None,
    ) raises:
        self.access_token = Optional(token)
        _ = self._send(self.request_builder.authenticate(token, session=session))

    def invalidate(
        mut self,
        session: Optional[String] = None,
    ) raises:
        self.access_token = None
        _ = self._send(self.request_builder.invalidate(session=session))

    # --- Live queries ---

    def live_raw(
        mut self,
        table: String,
        session: Optional[String] = None,
    ) raises -> RpcResponse:
        if not self.capabilities().live_queries:
            fail_unsupported_feature("live queries are not supported by this engine")
        return self._send(self.request_builder.live_query(table, session=session))

    def live_query(
        mut self,
        table: String,
        session: Optional[String] = None,
    ) raises -> String:
        var resp = self.live_raw(table, session=session)
        if resp.result:
            var raw = resp.result.value()
            # Strip surrounding quotes if the result is a JSON string
            if raw.byte_length() >= 2 and matches_at(raw, 0, '"') and matches_at(raw, raw.byte_length() - 1, '"'):
                return (byte_str(raw, 1, raw.byte_length() - 1))
            return raw
        return ""

    def kill(
        mut self,
        query_id: String,
        session: Optional[String] = None,
    ) raises:
        if not self.capabilities().live_queries:
            fail_unsupported_feature("kill is not supported by this engine")
        _ = self._send(self.request_builder.kill_query(query_id, session=session))

    def poll_notifications(mut self) -> List[LiveNotificationRaw]:
        var out = List[LiveNotificationRaw]()
        if not self.active_engine:
            return out^
        while True:
            var notif = self.active_engine.value().pop_any_notification()
            if not notif:
                break
            out.append(notif.value().copy())
        return out^

    # --- Sessions ---

    def sessions(mut self) raises -> RpcResponse:
        if not self.capabilities().sessions:
            fail_unsupported_feature("sessions are not supported by this engine")
        return self._send(self.request_builder.make("sessions"))

    def attach(mut self, session_id: Optional[String] = None) raises -> String:
        if not self.capabilities().sessions:
            fail_unsupported_feature("attach is not supported by this engine")

        var created = session_id
        if not created:
            created = Optional("session-" + self.request_builder.new_id())

        _ = self._send(self.request_builder.attach(created.value()))
        return created.value()

    def detach(mut self, session_id: String) raises:
        if not self.capabilities().sessions:
            fail_unsupported_feature("detach is not supported by this engine")
        _ = self._send(self.request_builder.detach(session_id))

    def new_session(mut self) raises -> AsyncSessionHandle:
        var id = self.attach()
        return AsyncSessionHandle(self.copy(), Optional(id))

    # --- Transactions ---
    #
    # SurrealDB wraps every `query` RPC in its own implicit BEGIN/COMMIT,
    # so a transaction must live in a single multi-statement query. The
    # handle below buffers statements and flushes them on commit(); the
    # design works the same on HTTP and WS.

    def begin_transaction(
        mut self,
        session: Optional[String] = None,
    ) -> AsyncTransactionHandle:
        return AsyncTransactionHandle(self.copy(), None, session)

    def transaction_multi(
        mut self,
        statements: List[String],
        session: Optional[String] = None,
    ) raises -> RpcResponse:
        """Wraps `statements` in `BEGIN TRANSACTION;` ... `COMMIT TRANSACTION;`
        and sends as one query. Atomic regardless of transport."""
        var sql = String("BEGIN TRANSACTION;")
        for i in range(len(statements)):
            sql += " " + statements[i]
            if not statements[i].endswith(";"):
                sql += ";"
        sql += " COMMIT TRANSACTION;"
        return self.query(sql, session=session)

    # --- API ---

    def api(
        mut self,
        path: String,
        method: String = "GET",
        session: Optional[String] = None,
        txn: Optional[String] = None,
    ) raises -> RpcResponse:
        if not self.capabilities().api_rpc:
            fail_unsupported_feature("api RPC is not supported by this engine")
        var params = List[List[UInt8]]()
        params.append(self.cbor.encode_text(path))
        params.append(self.cbor.encode_text(method))
        return self._send(self.request_builder.make("api", params=params^, session=session, txn=txn))

    # --- Internal ---

    def _send(mut self, request: RpcRequest) raises -> RpcResponse:
        if not self.connected:
            fail_connection("client is not connected")

        var payload: List[UInt8]
        if self.format == "json":
            payload = self.json.encode_rpc_request(request)
        else:
            payload = self.cbor.encode_rpc_request(request)

        if not self.active_engine:
            fail_connection("no active engine")
        var response_payload = self.active_engine.value().round_trip(payload)

        if self.format == "json":
            return self.json.decode_rpc_response(response_payload)
        return self.cbor.decode_rpc_response(response_payload)

    def _build_engine(mut self, endpoint: String) -> ActiveEngine:
        if endpoint.startswith("http://") or endpoint.startswith("https://"):
            var auth_header: Optional[String] = None
            if self.access_token:
                var tok = self.access_token.value()
                # Pass-through if there's already a scheme; otherwise
                # assume a raw JWT and prepend `Bearer`.
                if (
                    tok.startswith("Bearer ")
                    or tok.startswith("Basic ")
                    or tok.startswith("Digest ")
                ):
                    auth_header = Optional(tok)
                else:
                    auth_header = Optional("Bearer " + tok)
            return ActiveEngine.http_engine(
                HttpTransport(
                    endpoint,
                    auth_header=auth_header,
                    namespace=self.namespace,
                    database=self.database,
                    timeout_ms=self.options.timeout_ms,
                    tls_insecure=self.tls_insecure,
                    format=self.format,
                )
            )
        return ActiveEngine.ws_engine(
            WebSocketTransport(
                endpoint,
                format=self.format,
                tls_insecure=self.tls_insecure,
            )
        )


struct AsyncSessionHandle(Copyable, Movable):
    var client: AsyncSurrealClient
    var session_id: Optional[String]

    def __init__(out self, var client: AsyncSurrealClient, session_id: Optional[String]):
        self.client = client^
        self.session_id = session_id

    def use(mut self, namespace: String, database: String) raises:
        self.client.use(namespace, database, session=self.session_id)

    def query(mut self, query: String, bindings_json: String = "{}") raises -> RpcResponse:
        return self.client.query(query, bindings_json, session=self.session_id)

    def create(mut self, var target: SurrealValue) -> MutateBuilder[AsyncSurrealClient]:
        var b = self.client.create(target^)
        if self.session_id:
            return b^.in_session(self.session_id.value())
        return b^

    def select(mut self, var target: SurrealValue) -> SelectBuilder[AsyncSurrealClient]:
        var b = self.client.select(target^)
        if self.session_id:
            return b^.in_session(self.session_id.value())
        return b^

    def set(mut self, name: String, var value_cbor: List[UInt8]) raises:
        self.client.set(name, value_cbor^, session=self.session_id)

    def set_string(mut self, name: String, value: String) raises:
        self.client.set_string(name, value, session=self.session_id)

    def unset(mut self, name: String) raises:
        self.client.unset(name, session=self.session_id)

    def begin_transaction(mut self) -> AsyncTransactionHandle:
        return self.client.begin_transaction(session=self.session_id)

    def close_session(mut self) raises:
        if self.session_id:
            self.client.detach(self.session_id.value())


struct AsyncTransactionHandle(Copyable, Movable):
    """Buffers statements between begin and commit. Nothing hits the
    server until `commit()`, so `cancel()` is a local drop. `commit()`
    returns the response for the whole batch."""

    var client: AsyncSurrealClient
    var session_id: Optional[String]
    var statements: List[String]
    var txn_id: Optional[String]  # kept for backwards-compatible field access

    def __init__(
        out self,
        var client: AsyncSurrealClient,
        txn_id: Optional[String],
        session_id: Optional[String],
    ):
        self.client = client^
        self.session_id = session_id
        self.statements = List[String]()
        self.txn_id = txn_id

    def query(mut self, query: String, bindings_json: String = "{}") -> RpcResponse:
        # Buffer for the upcoming COMMIT. The returned response is a
        # synthetic "queued" placeholder; the real per-statement results
        # land in `commit()`'s response.
        self.statements.append(query)
        return RpcResponse(result=Optional(String("queued")))

    def create(mut self, thing: String, content_json: String) -> RpcResponse:
        self.statements.append("CREATE " + thing + " CONTENT " + content_json + ";")
        return RpcResponse(result=Optional(String("queued")))

    def select(mut self, thing: String) -> RpcResponse:
        self.statements.append("SELECT * FROM " + thing + ";")
        return RpcResponse(result=Optional(String("queued")))

    def commit(mut self) raises -> RpcResponse:
        var stmts = self.statements.copy()
        self.statements = List[String]()
        return self.client.transaction_multi(stmts, session=self.session_id)

    def cancel(mut self):
        # Nothing was sent; drop the buffered work.
        self.statements = List[String]()


struct SurrealClient(Copyable, Movable):
    var inner: AsyncSurrealClient

    def __init__(out self, options: Optional[ClientOptions] = None):
        self.inner = AsyncSurrealClient(options)

    def connect(
        mut self,
        endpoint: String,
        connect_options: Optional[ConnectOptions] = None,
    ) -> Bool:
        return self.inner.connect(endpoint, connect_options)

    def close(mut self):
        self.inner.close()

    def use(mut self, namespace: String, database: String) raises:
        self.inner.use(namespace, database)

    def query(mut self, query: String, bindings_json: String = "{}") raises -> RpcResponse:
        return self.inner.query(query, bindings_json)

    # The blocking client exposes the same builders as the async one.

    def run_bound(
        mut self,
        bound: BoundQuery,
        session: Optional[String] = None,
        txn: Optional[String] = None,
    ) raises -> RpcResponse:
        return self.inner.run_bound(bound, session, txn)

    def select(mut self, var target: SurrealValue) -> SelectBuilder[AsyncSurrealClient]:
        return self.inner.select(target^)

    def select_table(mut self, table: String) -> SelectBuilder[AsyncSurrealClient]:
        return self.inner.select_table(table)

    def create(mut self, var target: SurrealValue) -> MutateBuilder[AsyncSurrealClient]:
        return self.inner.create(target^)

    def create_table(mut self, table: String) -> MutateBuilder[AsyncSurrealClient]:
        return self.inner.create_table(table)

    def update(mut self, var target: SurrealValue) -> MutateBuilder[AsyncSurrealClient]:
        return self.inner.update(target^)

    def upsert(mut self, var target: SurrealValue) -> MutateBuilder[AsyncSurrealClient]:
        return self.inner.upsert(target^)

    def delete(mut self, var target: SurrealValue) -> DeleteBuilder[AsyncSurrealClient]:
        return self.inner.delete(target^)

    def insert(
        mut self, table: Optional[String], var data: SurrealValue
    ) -> InsertBuilder[AsyncSurrealClient]:
        return self.inner.insert(table, data^)

    def insert_into(
        mut self, table: String, var data: SurrealValue
    ) -> InsertBuilder[AsyncSurrealClient]:
        return self.inner.insert_into(table, data^)

    def relate(
        mut self,
        var from_value: SurrealValue,
        var edge: SurrealValue,
        var to_value: SurrealValue,
    ) -> RelateBuilder[AsyncSurrealClient]:
        return self.inner.relate(from_value^, edge^, to_value^)

    def run(mut self, name: String, var args: List[SurrealValue]) -> RunBuilder[AsyncSurrealClient]:
        return self.inner.run(name, args^)

    def live(mut self, var target: SurrealValue) -> LiveBuilder[AsyncSurrealClient]:
        return self.inner.live(target^)

    def live_table(mut self, table: String) -> LiveBuilder[AsyncSurrealClient]:
        return self.inner.live_table(table)

    def auth(mut self) raises -> RpcResponse:
        return self.inner.auth()

    def health(mut self) raises:
        self.inner.health()

    def version(mut self) raises -> RpcResponse:
        return self.inner.version()

    def is_connected(self) -> Bool:
        return self.inner.is_connected()

    def set_string(mut self, name: String, value: String) raises:
        self.inner.set_string(name, value)

    def set_int(mut self, name: String, value: Int) raises:
        self.inner.set_int(name, value)

    def unset(mut self, name: String) raises:
        self.inner.unset(name)

    def call(
        mut self,
        fn_name: String,
        var args: List[List[UInt8]],
    ) raises -> RpcResponse:
        return self.inner.call(fn_name, args^)

    def signin(
        mut self,
        var credentials_cbor: List[UInt8],
    ) raises -> RpcResponse:
        return self.inner.signin(credentials_cbor^)

    def authenticate(mut self, token: String) raises:
        self.inner.authenticate(token)

    def invalidate(mut self) raises:
        self.inner.invalidate()

    def begin_transaction(mut self) -> TransactionHandle:
        return TransactionHandle(self.inner.begin_transaction())

    def new_session(mut self) raises -> SessionHandle:
        return SessionHandle(self.inner.new_session())


struct SessionHandle(Copyable, Movable):
    var inner: AsyncSessionHandle

    def __init__(out self, var inner: AsyncSessionHandle):
        self.inner = inner^

    def use(mut self, namespace: String, database: String) raises:
        self.inner.use(namespace, database)

    def query(mut self, query: String, bindings_json: String = "{}") raises -> RpcResponse:
        return self.inner.query(query, bindings_json)

    def set_string(mut self, name: String, value: String) raises:
        self.inner.set_string(name, value)

    def unset(mut self, name: String) raises:
        self.inner.unset(name)

    def begin_transaction(mut self) -> TransactionHandle:
        return TransactionHandle(self.inner.begin_transaction())

    def close_session(mut self) raises:
        self.inner.close_session()


struct TransactionHandle(Copyable, Movable):
    var inner: AsyncTransactionHandle

    def __init__(out self, var inner: AsyncTransactionHandle):
        self.inner = inner^

    def query(mut self, query: String, bindings_json: String = "{}") -> RpcResponse:
        return self.inner.query(query, bindings_json)

    def commit(mut self) raises -> RpcResponse:
        return self.inner.commit()

    def cancel(mut self):
        self.inner.cancel()
