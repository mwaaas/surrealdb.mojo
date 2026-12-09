# Typed views over AgentMemory response bodies.
#
# Each struct decodes the headline fields a caller reaches for first and keeps
# the parsed `raw` tree around for everything else (the full response is large
# and evolves faster than a hand-written SDK should chase). Field names follow
# the wire shape from `doc/spec/enduser.swagger.json`: the server emits
# camelCase (`sessionId`, `queryMs`, `contentHash`), so the typed accessors do
# too.

from std.collections import List, Optional

from .json import JsonValue, parse_json


struct MemoryHit(Copyable, Movable):
    var id: String
    var text: String
    var source: String
    var score: Float64

    def __init__(out self, var raw: JsonValue) raises:
        self.id = raw.get_str_or("id", "")
        self.text = raw.get_str_or("text", "")
        # `source` is a `ResultKind` enum the server renders as a bare string.
        var src = raw.get("source")
        if src and src.value().kind == "string":
            self.source = src.value().as_string()
        else:
            self.source = ""
        self.score = raw.get_float_or("score", 0.0)


struct QueryResult(Copyable, Movable):
    var tier: String
    var query_ms: Int
    var hits: List[MemoryHit]
    var seed_entities: List[String]
    var classification_kind: String
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue) raises:
        self.tier = raw.get_str_or("tier", "")
        self.query_ms = raw.get_int_or("queryMs", 0)
        self.classification_kind = raw.get_str_or("classificationKind", "")
        self.hits = List[MemoryHit]()
        var hits = raw.get("hits")
        if hits and hits.value().is_array():
            var arr = hits.value().copy()
            for i in range(arr.count()):
                self.hits.append(MemoryHit(arr.at(i)))
        self.seed_entities = List[String]()
        var seeds = raw.get("seedEntities")
        if seeds and seeds.value().is_array():
            var s = seeds.value().copy()
            for i in range(s.count()):
                self.seed_entities.append(s.at(i).as_string())
        self.raw = raw^


struct FactsResult(Copyable, Movable):
    var mode: String
    var session_id: String
    var turn_id: String
    var chunk_id: String
    var preview: Bool
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.mode = raw.get_str_or("mode", "")
        self.session_id = raw.get_str_or("sessionId", "")
        self.turn_id = raw.get_str_or("turnId", "")
        self.chunk_id = raw.get_str_or("chunkId", "")
        self.preview = raw.get_bool_or("preview", False)
        self.raw = raw^

    def extraction(self) -> Optional[JsonValue]:
        return self.raw.get("extraction")


struct FactsBatchResult(Copyable, Movable):
    var session_id: String
    var turn_ids: List[String]
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.session_id = raw.get_str_or("sessionId", "")
        self.turn_ids = List[String]()
        var t = raw.get("turnIds")
        if t and t.value().is_array():
            var arr = t.value().copy()
            for i in range(arr.count()):
                self.turn_ids.append(arr.at(i).as_string())
        self.raw = raw^


struct ChatResult(Copyable, Movable):
    var reply: String
    var session_id: String
    var trace_id: String
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.reply = raw.get_str_or("reply", "")
        self.session_id = raw.get_str_or("sessionId", "")
        self.trace_id = raw.get_str_or("traceId", "")
        self.raw = raw^

    def memory_updates(self) -> Optional[JsonValue]:
        return self.raw.get("memoryUpdates")


struct ForgetResult(Copyable, Movable):
    var deleted: Int
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue) raises:
        self.deleted = raw.get_int_or("deleted", 0)
        self.raw = raw^


struct UploadResult(Copyable, Movable):
    var id: String
    var status: String
    var content_hash: String
    var deduplicated: Bool
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.id = raw.get_str_or("id", "")
        self.status = raw.get_str_or("status", "")
        self.content_hash = raw.get_str_or("contentHash", "")
        self.deduplicated = raw.get_bool_or("deduplicated", False)
        self.raw = raw^


def parse_query_result(body: String) raises -> QueryResult:
    return QueryResult(parse_json(body))


def parse_facts_result(body: String) raises -> FactsResult:
    return FactsResult(parse_json(body))


def parse_facts_batch_result(body: String) -> FactsBatchResult:
    return FactsBatchResult(parse_json(body))


def parse_chat_result(body: String) raises -> ChatResult:
    return ChatResult(parse_json(body))


def parse_forget_result(body: String) raises -> ForgetResult:
    return ForgetResult(parse_json(body))


def parse_upload_result(body: String) raises -> UploadResult:
    return UploadResult(parse_json(body))


# --------------------------------------------------------------------------- #
# Introspection and maintenance results                                        #
# --------------------------------------------------------------------------- #


struct ConsolidateResult(Copyable, Movable):
    var created: Int
    var updated: Int
    var superseded: Int
    var dry_run: Bool
    var trace_id: String
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue) raises:
        self.created = raw.get_int_or("created", 0)
        self.updated = raw.get_int_or("updated", 0)
        self.superseded = raw.get_int_or("superseded", 0)
        self.dry_run = raw.get_bool_or("dryRun", False)
        self.trace_id = raw.get_str_or("traceId", "")
        self.raw = raw^


struct ReflectResult(Copyable, Movable):
    var reflection: String
    var trace_id: String
    var evidence: List[String]
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.reflection = raw.get_str_or("reflection", "")
        self.trace_id = raw.get_str_or("traceId", "")
        self.evidence = List[String]()
        var ev = raw.get("evidence")
        if ev and ev.value().is_array():
            var arr = ev.value().copy()
            for i in range(arr.count()):
                self.evidence.append(arr.at(i).as_string())
        self.raw = raw^


struct ElaborateResult(Copyable, Movable):
    var relations_emitted: Int
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue) raises:
        self.relations_emitted = raw.get_int_or("relationsEmitted", 0)
        self.raw = raw^


struct ContextQueryResult(Copyable, Movable):
    var context: String
    var query_ms: Int
    var tier: String
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue) raises:
        self.context = raw.get_str_or("context", "")
        self.query_ms = raw.get_int_or("queryMs", 0)
        self.tier = raw.get_str_or("tier", "")
        self.raw = raw^


struct WhoamiResult(Copyable, Movable):
    var principal_id: String
    var display_name: String
    var kind: String
    var enforce: Bool
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.principal_id = raw.get_str_or("principalId", "")
        self.display_name = raw.get_str_or("displayName", "")
        self.kind = raw.get_str_or("kind", "")
        self.enforce = raw.get_bool_or("enforce", False)
        self.raw = raw^


struct StateResult(Copyable, Movable):
    """The structured-state response. The five families (`identity`,
    `knowledge`, `context`, `instructions`, `unknowns`) are large and nested,
    so they are exposed through the parsed `raw` tree."""

    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.raw = raw^


struct ProfileResult(Copyable, Movable):
    """The profile response (`static`, `dynamic`, `preferences`,
    `instructions`). Each is a list, surfaced through `raw`."""

    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.raw = raw^


struct AuditResult(Copyable, Movable):
    var raw: JsonValue

    def __init__(out self, var raw: JsonValue):
        self.raw = raw^

    def rows_count(self) -> Int:
        var rows = self.raw.get("rows")
        if rows and rows.value().is_array():
            return rows.value().count()
        return 0


def parse_consolidate_result(body: String) raises -> ConsolidateResult:
    return ConsolidateResult(parse_json(body))


def parse_reflect_result(body: String) raises -> ReflectResult:
    return ReflectResult(parse_json(body))


def parse_elaborate_result(body: String) raises -> ElaborateResult:
    return ElaborateResult(parse_json(body))


def parse_context_query_result(body: String) raises -> ContextQueryResult:
    return ContextQueryResult(parse_json(body))


def parse_whoami_result(body: String) raises -> WhoamiResult:
    return WhoamiResult(parse_json(body))


def parse_state_result(body: String) -> StateResult:
    return StateResult(parse_json(body))


def parse_profile_result(body: String) -> ProfileResult:
    return ProfileResult(parse_json(body))


def parse_audit_result(body: String) raises -> AuditResult:
    return AuditResult(parse_json(body))
