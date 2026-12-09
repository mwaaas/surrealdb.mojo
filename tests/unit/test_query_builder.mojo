# Golden tests for the SurrealQL the builders compile.
#
# surrealdb.js v2 keeps snapshot files recording the exact statement each
# builder permutation emits; these assert the same shapes. `.compile()` makes
# the output directly checkable without a server.

from std.testing import TestSuite, assert_equal, assert_true, assert_false
from std.collections import List, Optional

from surrealdb import AsyncSurrealClient
from surrealdb.query import BoundQuery, Output, auth_query, kill_query
from surrealdb.value import SurrealValue


def _client() -> AsyncSurrealClient:
    """The builders only touch the executor in `.run()`, so an unconnected
    client is enough to exercise compilation."""
    return AsyncSurrealClient()


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


# ----- SELECT ---------------------------------------------------------------


def test_select_all_from_table() raises:
    var c = _client()
    var q = c.select_table("user").compile()
    assert_equal(q.query, "SELECT * FROM $bind__0")
    assert_equal(q.get_binding("bind__0").value().as_string(), "user")


def test_select_record_id_implies_only() raises:
    var c = _client()
    var q = c.select(SurrealValue.record_str("user", "alex")).compile()
    assert_equal(q.query, "SELECT * FROM ONLY $bind__0")


def test_select_only_can_be_forced() raises:
    var c = _client()
    var q = c.select_table("user").only().compile()
    assert_equal(q.query, "SELECT * FROM ONLY $bind__0")


def test_select_projection_binds_field_names() raises:
    var c = _client()
    var q = c.select_table("user").select_fields(_names("name", "age")).compile()
    assert_equal(q.query, "SELECT type::fields($bind__0) FROM $bind__1")
    assert_equal(len(q.get_binding("bind__0").value()), 2)


def test_select_value_projection() raises:
    var c = _client()
    var q = c.select_table("user").value("name").compile()
    assert_equal(q.query, "SELECT VALUE type::field($bind__0) FROM $bind__1")


def test_select_full_clause_order() raises:
    var c = _client()
    var q = (
        c.select_table("user")
        .where("age > 18")
        .start(10)
        .limit(5)
        .fetch(_names("posts"))
        .timeout_after(SurrealValue.duration(5, 0))
        .compile()
    )
    assert_equal(
        q.query,
        "SELECT * FROM $bind__0 WHERE age > 18 START 10 LIMIT 5"
        " FETCH type::fields($bind__1) TIMEOUT 5s",
    )


def test_select_target_is_never_spliced_into_the_statement() raises:
    """A target containing SurrealQL must stay a bound value."""
    var c = _client()
    var q = c.select_table("user; DELETE user").compile()
    assert_equal(q.query, "SELECT * FROM $bind__0")
    assert_false("DELETE" in q.query)


# ----- CREATE / UPDATE / UPSERT --------------------------------------------


def test_create_content() raises:
    var c = _client()
    var data = SurrealValue.object()
    data.set("name", SurrealValue.string("alex"))
    var q = c.create_table("user").content(data^).compile()
    assert_equal(q.query, "CREATE $bind__0 CONTENT $bind__1")
    assert_equal(q.get_binding("bind__1").value().get_or_null("name").as_string(), "alex")


def test_update_merge_and_where() raises:
    var c = _client()
    var data = SurrealValue.object()
    data.set("active", SurrealValue.boolean(True))
    var q = c.update(SurrealValue.table("user")).merge(data^).where("age > 18").compile()
    assert_equal(q.query, "UPDATE $bind__0 MERGE $bind__1 WHERE age > 18")


def test_upsert_replace_with_output() raises:
    var c = _client()
    var q = (
        c.upsert(SurrealValue.record_str("user", "alex"))
        .replace(SurrealValue.object())
        .output(Output.AFTER)
        .compile()
    )
    assert_equal(q.query, "UPSERT ONLY $bind__0 REPLACE $bind__1 RETURN AFTER")


def test_create_patch() raises:
    var c = _client()
    var q = c.create_table("user").patch(SurrealValue.empty_array()).compile()
    assert_equal(q.query, "CREATE $bind__0 PATCH $bind__1")


def test_create_has_no_where_clause() raises:
    """CREATE takes no WHERE, so setting one must not emit it."""
    var c = _client()
    var q = c.create_table("user").where("age > 18").compile()
    assert_equal(q.query, "CREATE $bind__0")


def test_unknown_output_clause_raises() raises:
    var c = _client()
    var raised = False
    try:
        _ = c.update(SurrealValue.table("user")).output("sideways").compile()
    except:
        raised = True
    assert_true(raised, "an unknown RETURN clause must raise")


# ----- DELETE ---------------------------------------------------------------


def test_delete_defaults_to_return_before() raises:
    """Surrealdb.js returns the removed rows by default."""
    var c = _client()
    var q = c.delete(SurrealValue.table("user")).compile()
    assert_equal(q.query, "DELETE $bind__0 RETURN BEFORE")


def test_delete_with_where_and_explicit_output() raises:
    var c = _client()
    var q = (
        c.delete(SurrealValue.table("user")).where("age < 13").output(Output.NONE).compile()
    )
    assert_equal(q.query, "DELETE $bind__0 WHERE age < 13 RETURN NONE")


# ----- INSERT ---------------------------------------------------------------


def test_insert_into_table() raises:
    var c = _client()
    var q = c.insert_into("user", SurrealValue.empty_array()).compile()
    assert_equal(q.query, "INSERT INTO $bind__0 $bind__1")


def test_insert_relation_and_ignore() raises:
    """`INSERT RELATION` is reached by chaining `.relation()`."""
    var c = _client()
    var q = (
        c.insert_into("likes", SurrealValue.empty_array()).relation().ignore().compile()
    )
    assert_equal(q.query, "INSERT RELATION IGNORE INTO $bind__0 $bind__1")


def test_insert_without_table() raises:
    var c = _client()
    var q = c.insert(None, SurrealValue.empty_array()).compile()
    assert_equal(q.query, "INSERT $bind__0")


# ----- RELATE ---------------------------------------------------------------


def test_relate_compiles_the_arrow_form() raises:
    """`RELATE a->edge->b`, with all three operands bound."""
    var c = _client()
    var q = c.relate(
        SurrealValue.record_str("user", "alex"),
        SurrealValue.table("likes"),
        SurrealValue.record_str("post", "1"),
    ).compile()
    assert_equal(q.query, "RELATE $bind__0->$bind__1->$bind__2")


def test_relate_with_content_and_unique() raises:
    var c = _client()
    var q = (
        c.relate(
            SurrealValue.record_str("user", "alex"),
            SurrealValue.table("likes"),
            SurrealValue.record_str("post", "1"),
        )
        .unique()
        .content(SurrealValue.object())
        .compile()
    )
    assert_equal(q.query, "RELATE $bind__0->$bind__1->$bind__2 UNIQUE CONTENT $bind__3")


# ----- RUN ------------------------------------------------------------------


def test_run_function_with_args() raises:
    var c = _client()
    var args = List[SurrealValue]()
    args.append(SurrealValue.integer(1))
    args.append(SurrealValue.string("x"))
    var q = c.run("fn::greet", args^).compile()
    assert_equal(q.query, "fn::greet($bind__0, $bind__1)")


def test_run_with_version() raises:
    var c = _client()
    var q = c.run("fn::greet", List[SurrealValue]()).at_version("1.0.0").compile()
    assert_equal(q.query, "fn::greet<1.0.0>()")


def test_run_rejects_an_unsafe_function_name() raises:
    """The function name is the one thing that cannot be bound, so it is
    validated instead."""
    var c = _client()
    var raised = False
    try:
        _ = c.run("fn::x(); DELETE user; --", List[SurrealValue]()).compile()
    except:
        raised = True
    assert_true(raised, "an invalid function name must raise")

    raised = False
    try:
        _ = c.run("fn::x", List[SurrealValue]()).at_version("1.0; DROP").compile()
    except:
        raised = True
    assert_true(raised, "an invalid function version must raise")


# ----- LIVE / KILL / AUTH ---------------------------------------------------


def test_live_select() raises:
    var c = _client()
    var q = c.live_table("user").where("age > 18").compile()
    assert_equal(q.query, "LIVE SELECT * FROM $bind__0 WHERE age > 18")


def test_live_diff() raises:
    var c = _client()
    var q = c.live_table("user").diff().compile()
    assert_equal(q.query, "LIVE SELECT DIFF FROM $bind__0")


def test_kill_writes_a_uuid_literal() raises:
    """KILL does not accept parameters, so the id is written as a literal.
    surrealdb.js makes the same exception."""
    var q = kill_query("8c6b0f5a-1e2d-4c3b-9a7e-0d1f2e3a4b5c")
    assert_equal(q.query, 'KILL u"8c6b0f5a-1e2d-4c3b-9a7e-0d1f2e3a4b5c"')


def test_auth_query() raises:
    assert_equal(auth_query().query, "SELECT * FROM ONLY $auth")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
