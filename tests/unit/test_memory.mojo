from std.testing import TestSuite, assert_equal, assert_true, assert_false
from std.collections import List, Optional

from surrealdb.memory.json import parse_json, JsonBuilder, str_array_json, json_escape
from surrealdb.memory.retry import (
    sha256_hex,
    idempotency_key,
    is_retryable_status,
    backoff_ms,
    RetryPolicy,
)
from surrealdb.memory.streaming import parse_sse, assemble_reply
from surrealdb.memory.errors import kind_for_status, MemoryErrorKind
from surrealdb.memory.util import quote_component, QueryString, body_or_none
from surrealdb.memory.connection import Connection
from surrealdb.memory.scope import (
    is_empty_scope,
    normalise_scope,
    scope_all,
    scope_any,
    scope_one,
    scope_pairs,
    scope_path,
    scope_sets_json,
)
from surrealdb.memory.models import (
    parse_query_result,
    parse_facts_result,
    parse_chat_result,
    parse_forget_result,
    parse_upload_result,
    parse_consolidate_result,
    parse_reflect_result,
    parse_elaborate_result,
    parse_context_query_result,
    parse_whoami_result,
    parse_audit_result,
)
from surrealdb._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


def _bytes(s: String) -> List[UInt8]:
    var b = List[UInt8]()
    for c in s.as_bytes():
        b.append(c)
    return b^


# --------------------------------------------------------------------------- #
# SHA-256 + idempotency                                                        #
# --------------------------------------------------------------------------- #


def test_sha256_empty() raises:
    assert_equal(
        sha256_hex(_bytes("")),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    )


def test_sha256_abc() raises:
    assert_equal(
        sha256_hex(_bytes("abc")),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    )


def test_sha256_long() raises:
    # NIST 448-bit message vector.
    assert_equal(
        sha256_hex(
            _bytes("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
        ),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
    )


def test_idempotency_key_is_hex64() raises:
    var key = idempotency_key("POST", "/api/v1/c/facts", '{"text":"hi"}')
    assert_equal(key.byte_length(), 64)
    for i in range(key.byte_length()):
        var c = byte_str(key, i, i + 1)
        assert_true((c >= "0" and c <= "9") or (c >= "a" and c <= "f"))


def test_retryable_status() raises:
    assert_true(is_retryable_status(503))
    assert_true(is_retryable_status(429))
    assert_false(is_retryable_status(404))
    assert_false(is_retryable_status(200))


def test_backoff_is_capped() raises:
    var p = RetryPolicy(
        max_attempts=5, base_ms=250, max_ms=4000, bucket_seconds=30
    )
    assert_equal(backoff_ms(1, p), 250)
    assert_equal(backoff_ms(2, p), 500)
    assert_equal(backoff_ms(3, p), 1000)
    assert_true(backoff_ms(10, p) <= 4000)


# --------------------------------------------------------------------------- #
# JSON build + parse                                                           #
# --------------------------------------------------------------------------- #


def test_json_builder_fields() raises:
    var b = JsonBuilder()
    b.field_str("text", "I work at Acme")
    b.field_str("infer", "full")
    b.field_int("k", 10)
    b.field_bool("stream", True)
    assert_equal(
        b.finish(),
        '{"text":"I work at Acme","infer":"full","k":10,"stream":true}',
    )


def test_json_builder_raw_and_array() raises:
    var b = JsonBuilder()
    b.field_str("query", "x")
    var scope = List[String]()
    scope.append("org/acme")
    scope.append("user/tobie")
    b.field_str_array("scope", scope)
    assert_equal(
        b.finish(), '{"query":"x","scope":["org/acme","user/tobie"]}'
    )


def test_json_escape() raises:
    assert_equal(json_escape('a"b\n'), '"a\\"b\\n"')


def test_str_array_json() raises:
    var xs = List[String]()
    xs.append("facts")
    xs.append("passages")
    assert_equal(str_array_json(xs), '["facts","passages"]')


def test_parse_nested() raises:
    var v = parse_json('{"a":1,"b":{"c":"hi","d":[true,false,null]},"e":-3.5}')
    assert_true(v.is_object())
    assert_equal(v.get_int_or("a", 0), 1)
    var b = v.get("b").value().copy()
    assert_equal(b.get_str_or("c", "?"), "hi")
    var d = b.get("d").value().copy()
    assert_equal(d.count(), 3)
    assert_true(d.at(0).as_bool())
    assert_false(d.at(1).as_bool())
    assert_true(d.at(2).is_null())
    var e = v.get("e").value().copy()
    assert_true(e.as_float() < -3.0 and e.as_float() > -4.0)


def test_parse_unicode_escape() raises:
    var v = parse_json('{"smiley":"\\u263a","quote":"a\\"b"}')
    assert_equal(v.get_str_or("smiley", ""), chr(0x263A))
    assert_equal(v.get_str_or("quote", ""), 'a"b')


# --------------------------------------------------------------------------- #
# SSE parsing                                                                  #
# --------------------------------------------------------------------------- #


def test_parse_sse_deltas_and_done() raises:
    var stream = String("")
    stream += ": keep-alive\n"
    stream += 'data: {"delta":"Hel","sessionId":"s1","traceId":"t1"}\n\n'
    stream += 'data: {"delta":"lo"}\n\n'
    stream += "event: done\n"
    stream += 'data: {"done":true,"sessionId":"s1","traceId":"t1"}\n\n'
    var chunks = parse_sse(stream)
    assert_equal(len(chunks), 3)
    assert_equal(chunks[0].delta, "Hel")
    assert_equal(chunks[0].session_id.value(), "s1")
    assert_equal(chunks[1].delta, "lo")
    assert_true(chunks[2].done)
    assert_equal(assemble_reply(chunks), "Hello")


def test_parse_sse_done_sentinel() raises:
    var chunks = parse_sse('data: {"delta":"hi"}\n\ndata: [DONE]\n\n')
    assert_equal(len(chunks), 2)
    assert_equal(chunks[0].delta, "hi")
    assert_true(chunks[1].done)


# --------------------------------------------------------------------------- #
# Typed response models                                                        #
# --------------------------------------------------------------------------- #


def test_query_result() raises:
    var r = parse_query_result(
        '{"tier":"hybrid","queryMs":42,"classificationKind":"hybrid",'
        + '"seedEntities":["Acme"],"hits":[{"id":"a:1","text":"CTO at Acme",'
        + '"source":"attribute","score":0.91}],"trace":{}}'
    )
    assert_equal(r.tier, "hybrid")
    assert_equal(r.query_ms, 42)
    assert_equal(len(r.hits), 1)
    assert_equal(r.hits[0].id, "a:1")
    assert_equal(r.hits[0].source, "attribute")
    assert_true(r.hits[0].score > 0.9)
    assert_equal(len(r.seed_entities), 1)
    assert_equal(r.seed_entities[0], "Acme")


def test_facts_result() raises:
    var r = parse_facts_result(
        '{"mode":"full","sessionId":"sess:1","turnId":"turn:1","preview":false}'
    )
    assert_equal(r.mode, "full")
    assert_equal(r.session_id, "sess:1")
    assert_equal(r.turn_id, "turn:1")
    assert_false(r.preview)


def test_chat_result() raises:
    var r = parse_chat_result(
        '{"reply":"You are'
        ' CTO.","sessionId":"s:1","traceId":"t:1","memoryUpdates":{}}'
    )
    assert_equal(r.reply, "You are CTO.")
    assert_equal(r.session_id, "s:1")
    assert_equal(r.trace_id, "t:1")
    assert_true(r.memory_updates().__bool__())


def test_forget_result() raises:
    var r = parse_forget_result('{"deleted":7}')
    assert_equal(r.deleted, 7)


def test_upload_result() raises:
    var r = parse_upload_result(
        '{"id":"doc:1","status":"queued","contentHash":"abc","deduplicated":false}'
    )
    assert_equal(r.id, "doc:1")
    assert_equal(r.status, "queued")
    assert_equal(r.content_hash, "abc")
    assert_false(r.deduplicated)


# --------------------------------------------------------------------------- #
# Error mapping                                                                #
# --------------------------------------------------------------------------- #


def test_error_kind_mapping() raises:
    assert_equal(kind_for_status(401), MemoryErrorKind.AUTH)
    assert_equal(kind_for_status(403), MemoryErrorKind.SCOPE)
    assert_equal(kind_for_status(404), MemoryErrorKind.NOT_FOUND)
    assert_equal(kind_for_status(422), MemoryErrorKind.VALIDATION)
    assert_equal(kind_for_status(400), MemoryErrorKind.VALIDATION)
    assert_equal(kind_for_status(429), MemoryErrorKind.RATE_LIMIT)
    assert_equal(kind_for_status(503), MemoryErrorKind.SERVER)
    assert_equal(kind_for_status(418), MemoryErrorKind.API)


# --------------------------------------------------------------------------- #
# URL helpers                                                                  #
# --------------------------------------------------------------------------- #


def test_quote_component() raises:
    assert_equal(quote_component("acme-prod"), "acme-prod")
    assert_equal(quote_component("a b/c"), "a%20b%2Fc")
    assert_equal(
        quote_component("entity:Person/alex"), "entity%3APerson%2Falex"
    )
    assert_equal(quote_component("k=v"), "k%3Dv")
    # Unreserved set passes through untouched.
    assert_equal(quote_component("A1-_.~"), "A1-_.~")


def test_query_string() raises:
    var q = QueryString()
    q.add_str("principal", Optional(String("agent:1")))
    q.add_int("limit", Optional(50))
    q.add_str("kind", None)  # dropped
    assert_equal(q.finish(), "?principal=agent%3A1&limit=50")


def test_query_string_empty() raises:
    var q = QueryString()
    q.add_str("a", None)
    assert_equal(q.finish(), "")


def test_body_or_none() raises:
    assert_false(body_or_none("{}").__bool__())
    assert_true(body_or_none('{"a":1}').__bool__())


# --------------------------------------------------------------------------- #
# New typed models                                                             #
# --------------------------------------------------------------------------- #


def test_consolidate_result() raises:
    var r = parse_consolidate_result(
        '{"created":3,"updated":1,"superseded":2,"dryRun":true,"traceId":"t:1","outcomes":[]}'
    )
    assert_equal(r.created, 3)
    assert_equal(r.updated, 1)
    assert_equal(r.superseded, 2)
    assert_true(r.dry_run)
    assert_equal(r.trace_id, "t:1")


def test_reflect_result() raises:
    var r = parse_reflect_result(
        '{"reflection":"insight","traceId":"t:2","evidence":["a","b"],"persistedAttributes":[]}'
    )
    assert_equal(r.reflection, "insight")
    assert_equal(r.trace_id, "t:2")
    assert_equal(len(r.evidence), 2)
    assert_equal(r.evidence[1], "b")


def test_elaborate_result() raises:
    var r = parse_elaborate_result('{"relationsEmitted":4,"outcomes":[]}')
    assert_equal(r.relations_emitted, 4)


def test_context_query_result() raises:
    var r = parse_context_query_result(
        '{"context":"Tobie is CTO.","queryMs":12,"tier":"hybrid"}'
    )
    assert_equal(r.context, "Tobie is CTO.")
    assert_equal(r.query_ms, 12)
    assert_equal(r.tier, "hybrid")


def test_whoami_result() raises:
    var r = parse_whoami_result(
        '{"principalId":"agent:1","displayName":"Planner","kind":"agent","enforce":true,"grants":{}}'
    )
    assert_equal(r.principal_id, "agent:1")
    assert_equal(r.display_name, "Planner")
    assert_equal(r.kind, "agent")
    assert_true(r.enforce)


def test_audit_result() raises:
    var r = parse_audit_result('{"rows":[{"kind":"query"},{"kind":"write"}]}')
    assert_equal(r.rows_count(), 2)


# --------------------------------------------------------------------------- #
# Scope normalisation (surrealdb.py PR #264)                                   #
# --------------------------------------------------------------------------- #


def _clause(*paths: String) -> List[String]:
    var out = List[String]()
    for i in range(len(paths)):
        out.append(paths[i])
    return out^


def _dnf(*clauses: List[String]) -> List[List[String]]:
    var out = List[List[String]]()
    for i in range(len(clauses)):
        out.append(clauses[i].copy())
    return out^


def test_normalise_scope_empty() raises:
    assert_equal(len(normalise_scope(List[List[String]]())), 0)
    assert_true(is_empty_scope(List[List[String]]()))


def test_scope_any_is_an_or_of_single_paths() raises:
    """`["a/1", "b/2"]` means a reader covering either one matches."""
    var out = scope_any(_clause("a/1", "b/2"))
    assert_equal(len(out), 2)
    assert_equal(len(out[0]), 1)
    assert_equal(out[0][0], "a/1")
    assert_equal(out[1][0], "b/2")


def test_scope_all_is_one_and_clause() raises:
    var out = scope_all(_clause("team/b", "clearance/secret"))
    assert_equal(len(out), 1)
    assert_equal(len(out[0]), 2)


def test_scope_one() raises:
    var out = scope_one("team/eng")
    assert_equal(len(out), 1)
    assert_equal(out[0][0], "team/eng")


def test_normalise_dedups_within_a_clause_preserving_order() raises:
    var out = normalise_scope(_dnf(_clause("org/acme", "team/eng", "org/acme")))
    assert_equal(len(out), 1)
    assert_equal(len(out[0]), 2)
    assert_equal(out[0][0], "org/acme")
    assert_equal(out[0][1], "team/eng")


def test_normalise_drops_empties_and_empty_clauses() raises:
    var out = normalise_scope(_dnf(_clause("", ""), _clause("a", ""), _clause("")))
    assert_equal(len(out), 1)
    assert_equal(len(out[0]), 1)
    assert_equal(out[0][0], "a")


def test_scope_sets_json_shape() raises:
    """The wire form is an array of arrays, not a flat list."""
    var out = scope_sets_json(_dnf(_clause("team/a"), _clause("team/b", "clearance/secret")))
    assert_equal(out, '[["team/a"],["team/b","clearance/secret"]]')
    assert_equal(scope_sets_json(List[List[String]]()), "[]")


def test_scope_path_pair() raises:
    assert_equal(scope_path("team", "eng"), "team/eng")


def test_scope_pairs_to_slash_paths() raises:
    var pairs = List[Tuple[String, String]]()
    pairs.append(Tuple(String("org"), String("acme")))
    pairs.append(Tuple(String("team"), String("eng")))
    var out = scope_pairs(pairs)
    assert_equal(len(out), 2)
    assert_equal(out[0], "org/acme")
    assert_equal(out[1], "team/eng")


def test_scope_serialises_in_remember_body() raises:
    var b = JsonBuilder()
    b.field_str("text", "x")
    b.field_raw("scopes", scope_sets_json(_dnf(_clause("team/eng", "org/acme", "team/eng"))))
    assert_equal(b.finish(), '{"text":"x","scopes":[["team/eng","org/acme"]]}')


def _header(conn: Connection, name: String) -> String:
    var headers = conn._headers(None, "application/json", None)
    for h in headers:
        if h.name == name:
            return h.value
    return ""


def test_auth_uses_bearer_not_the_api_key_header() raises:
    """SecuritySchemes.api_key is {type: http, scheme: bearer}. An earlier
    revision of the API took a raw `API-KEY` header; the server no longer
    reads it, so sending that spelling authenticates nothing."""
    var conn = Connection("https://example.invalid", "sp-abc-secret")
    assert_equal(_header(conn, "Authorization"), "Bearer sp-abc-secret")
    assert_equal(_header(conn, "API-KEY"), "")


def test_user_agent_identifies_the_mojo_client() raises:
    var conn = Connection("https://example.invalid", "k")
    assert_true(_header(conn, "User-Agent").startswith("surrealdb-memory-mojo/"))


def test_delegation_header_keeps_its_wire_name() raises:
    """`X-Spectron-On-Behalf-Of` is the header the server matches on; it is
    not an SDK identifier and does not get renamed with the package."""
    var conn = Connection("https://example.invalid", "k")
    var headers = conn._headers(None, "application/json", Optional(String("principal:planner")))
    var found = ""
    for h in headers:
        if h.name == "X-Spectron-On-Behalf-Of":
            found = h.value
    assert_equal(found, "principal:planner")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
