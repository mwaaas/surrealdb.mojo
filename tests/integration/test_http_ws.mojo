from std.testing import TestSuite, assert_true, assert_false
from std.collections import Optional, List

from surrealdb import (
    AsyncSurrealClient,
    CborCodec,
    ConnectOptions,
    RpcFormat,
)


# Integration tests assume a SurrealDB instance is listening on
# http://localhost:8000 (and the same hostname for ws://).
#
# Both transports are exercised: HTTP via Basic auth (stateless), WS via
# the `signin` RPC followed by `use("test","test")` (stateful session).


def _root_creds() -> List[UInt8]:
    var codec = CborCodec()
    var pairs = List[Tuple[String, List[UInt8]]]()
    pairs.append(Tuple(String("user"), codec.encode_text("root")))
    pairs.append(Tuple(String("pass"), codec.encode_text("root")))
    return codec.encode_map(pairs)


def test_http_engine_builds() raises:
    var client = AsyncSurrealClient()
    _ = client.connect(
        "http://localhost:8000/rpc",
        ConnectOptions(namespace=Optional(String("test")), database=Optional(String("test"))),
    )
    assert_true(client.is_connected())


def test_http_query_returns_ok() raises:
    var client = AsyncSurrealClient()
    _ = client.connect(
        "http://localhost:8000/rpc",
        ConnectOptions(
            namespace=Optional(String("test")),
            database=Optional(String("test")),
            access_token=Optional(String("Basic cm9vdDpyb290")),
        ),
    )
    var resp = client.query("RETURN 1 + 1;")
    assert_true(resp.is_ok())


def test_http_query_returns_ok_json() raises:
    var client = AsyncSurrealClient()
    _ = client.connect(
        "http://localhost:8000/rpc",
        ConnectOptions(
            namespace=Optional(String("test")),
            database=Optional(String("test")),
            access_token=Optional(String("Basic cm9vdDpyb290")),
            format=RpcFormat.JSON,
        ),
    )
    var resp = client.query("RETURN 1 + 1;")
    assert_true(resp.is_ok())


def test_http_close_resets_state() raises:
    var client = AsyncSurrealClient()
    _ = client.connect("http://localhost:8000/rpc")
    assert_true(client.is_connected())
    client.close()
    assert_false(client.is_connected())


# ---------- WebSocket ----------


def test_ws_signin_and_query() raises:
    var client = AsyncSurrealClient()
    _ = client.connect(
        "ws://localhost:8000/rpc",
        ConnectOptions(
            namespace=Optional(String("test")),
            database=Optional(String("test")),
        ),
    )
    var auth = client.signin(_root_creds())
    assert_true(auth.is_ok())
    client.use("test", "test")

    var resp = client.query("RETURN 1 + 1;")
    assert_true(resp.is_ok())


def _ws_client_root() raises -> AsyncSurrealClient:
    var client = AsyncSurrealClient()
    _ = client.connect(
        "ws://localhost:8000/rpc",
        ConnectOptions(
            namespace=Optional(String("test")),
            database=Optional(String("test")),
        ),
    )
    _ = client.signin(_root_creds())
    client.use("test", "test")
    # Make sure NS/DB exist. SurrealDB lazy-creates them on first write,
    # but the test relies on them surviving between stateless connections.
    _ = client.query("DEFINE NAMESPACE IF NOT EXISTS test; DEFINE DATABASE IF NOT EXISTS test;")
    return client^


def _http_client_root() raises -> AsyncSurrealClient:
    var client = AsyncSurrealClient()
    _ = client.connect(
        "http://localhost:8000/rpc",
        ConnectOptions(
            namespace=Optional(String("test")),
            database=Optional(String("test")),
            access_token=Optional(String("Basic cm9vdDpyb290")),
        ),
    )
    _ = client.query("DEFINE NAMESPACE IF NOT EXISTS test; DEFINE DATABASE IF NOT EXISTS test;")
    return client^


def test_ws_transaction_commit_persists() raises:
    """Handle buffers two CREATEs; commit() flushes them in one
    multi-statement query. Rows are visible on a fresh connection."""
    var client = _ws_client_root()
    _ = client.query("REMOVE TABLE person;")

    var txn = client.begin_transaction()
    _ = txn.query("CREATE person:alice SET age = 30;")
    _ = txn.query("CREATE person:bob   SET age = 31;")
    var commit_resp = txn.commit()
    assert_true(commit_resp.is_ok())

    var reader = _ws_client_root()
    var sel = reader.query("SELECT * FROM person;")
    assert_true(sel.is_ok())
    var raw = sel.result.value() if sel.result else String("")
    assert_true(raw.find("person:alice").value() >= 0)
    assert_true(raw.find("person:bob").value() >= 0)


def test_ws_transaction_cancel_rolls_back() raises:
    """Cancel() drops the buffered statements before they're sent, so a
    later SELECT must not see the row."""
    var client = _ws_client_root()
    _ = client.query("REMOVE TABLE widget;")

    var txn = client.begin_transaction()
    _ = txn.query("CREATE widget:gizmo SET color = 'red';")
    txn.cancel()

    var reader = _ws_client_root()
    var sel = reader.query("SELECT * FROM widget;")
    assert_true(sel.is_ok())
    var raw = sel.result.value() if sel.result else String("")
    assert_false(raw.find("widget:gizmo"))


def test_http_transaction_via_handle() raises:
    """Same handle, HTTP transport. The buffered statements flush as one
    `transaction_multi` call when commit() runs."""
    var client = _http_client_root()
    _ = client.query("REMOVE TABLE car;")

    var txn = client.begin_transaction()
    _ = txn.query("CREATE car:a SET wheels = 4;")
    _ = txn.query("CREATE car:b SET wheels = 4;")
    var commit_resp = txn.commit()
    assert_true(commit_resp.is_ok())

    var reader = _http_client_root()
    var sel = reader.query("SELECT * FROM car;")
    assert_true(sel.is_ok())
    var raw = sel.result.value() if sel.result else String("")
    assert_true(raw.find("car:a").value() >= 0)
    assert_true(raw.find("car:b").value() >= 0)


def test_http_transaction_multi_commit_persists() raises:
    """`transaction_multi` is the imperative one-shot form: wraps the
    supplied statements in BEGIN/COMMIT and sends them as one query."""
    var client = _http_client_root()
    _ = client.query("REMOVE TABLE truck;")
    var stmts = List[String]()
    stmts.append("CREATE truck:a SET wheels = 6;")
    stmts.append("CREATE truck:b SET wheels = 6;")
    var resp = client.transaction_multi(stmts)
    assert_true(resp.is_ok())

    var reader = _http_client_root()
    var sel = reader.query("SELECT * FROM truck;")
    assert_true(sel.is_ok())
    var raw = sel.result.value() if sel.result else String("")
    assert_true(raw.find("truck:a").value() >= 0)
    assert_true(raw.find("truck:b").value() >= 0)


def test_http_transaction_inline_cancel_rolls_back() raises:
    """A hand-written `BEGIN; ... ; CANCEL;` batch commits nothing."""
    var client = _http_client_root()
    _ = client.query("REMOVE TABLE bolt;")
    var resp = client.query(
        "BEGIN TRANSACTION;"
        " CREATE bolt:x SET size = 8;"
        " CANCEL TRANSACTION;"
    )
    assert_true(resp.is_ok())

    var reader = _http_client_root()
    var sel = reader.query("SELECT * FROM bolt;")
    assert_true(sel.is_ok())
    var raw = sel.result.value() if sel.result else String("")
    assert_false(raw.find("bolt:x"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
