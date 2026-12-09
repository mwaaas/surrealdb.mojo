# Server-Sent Events parser for the `/chat` streaming endpoint.
#
# The HTTP layer collects the whole SSE stream to EOF; this module turns that
# byte stream into a list of typed `ChatChunk` frames. It accepts the canonical
# SSE shape (`event:` / `data:` lines separated by blank lines), tolerates
# `data: [DONE]`, and skips comment (`:`) keep-alive lines. The chunk fields
# mirror the TypeScript reference SDK so the two stay wire-compatible.

from std.collections import List, Optional

from .json import JsonValue, parse_json
from .._bytes import byte_str, bytes_str, byte_at, matches_at, find_bytes


struct ChatChunk(Copyable, Movable):
    var delta: String
    var trace_id: Optional[String]
    var session_id: Optional[String]
    var done: Bool
    var raw: String

    def __init__(
        out self,
        delta: String,
        done: Bool,
        trace_id: Optional[String] = None,
        session_id: Optional[String] = None,
        raw: String = "",
    ):
        self.delta = delta
        self.done = done
        self.trace_id = trace_id
        self.session_id = session_id
        self.raw = raw


def parse_sse(text: String) raises -> List[ChatChunk]:
    var chunks = List[ChatChunk]()
    var event = String("")
    var data_lines = List[String]()

    var lines = _split_lines(text)
    for li in range(len(lines)):
        var line = lines[li]
        if line.byte_length() == 0:
            if len(data_lines) > 0:
                chunks.append(_frame(event, _join_newline(data_lines)))
                data_lines = List[String]()
                event = String("")
            continue
        if line.startswith(":"):
            continue
        if line.startswith("event:"):
            event = String((byte_str(line, 6, line.byte_length())).strip())
        elif line.startswith("data:"):
            var d = (byte_str(line, 5, line.byte_length()))
            if d.byte_length() > 0 and matches_at(d, 0, " "):
                var _trimmed = (byte_str(d, 1, d.byte_length()))
                d = _trimmed^
            data_lines.append(d)

    # Tail flush when the stream ends without a trailing blank line.
    if len(data_lines) > 0:
        chunks.append(_frame(event, _join_newline(data_lines)))
    return chunks^


def assemble_reply(chunks: List[ChatChunk]) -> String:
    var out = String("")
    for i in range(len(chunks)):
        out += chunks[i].delta
    return out^


# --------------------------------------------------------------------------- #
# Internals                                                                    #
# --------------------------------------------------------------------------- #


def _frame(event: String, payload: String) raises-> ChatChunk:
    if payload == "[DONE]":
        return ChatChunk(delta="", done=True)
    if payload.byte_length() == 0 or not matches_at(payload, 0, "{"):
        # Non-JSON payload: treat the raw text as the delta.
        return ChatChunk(delta=payload, done=False, raw=payload)

    var obj = parse_json(payload)
    var trace_id = _pick(obj, "traceId", "trace_id")
    var session_id = _pick(obj, "sessionId", "session_id")
    var is_done = event == "done" or obj.get_bool_or("done", False)
    if is_done:
        return ChatChunk(
            delta="",
            done=True,
            trace_id=trace_id,
            session_id=session_id,
            raw=payload,
        )
    var delta = _pick(obj, "delta", "token")
    return ChatChunk(
        delta=delta.value() if delta else String(""),
        done=False,
        trace_id=trace_id,
        session_id=session_id,
        raw=payload,
    )


def _pick(obj: JsonValue, key_a: String, key_b: String) -> Optional[String]:
    var a = obj.get_str(key_a)
    if a:
        return a
    return obj.get_str(key_b)


def _split_lines(text: String) -> List[String]:
    var lines = List[String]()
    var start = 0
    var i = 0
    var n = text.byte_length()
    while i < n:
        var c = byte_str(text, i, i + 1)
        if c == "\n":
            var line = (byte_str(text, start, i))
            if line.byte_length() > 0 and matches_at(line, line.byte_length() - 1, "\r"):
                var _trimmed = (byte_str(line, 0, line.byte_length() - 1))
                line = _trimmed^
            lines.append(line)
            start = i + 1
        i += 1
    if start < n:
        lines.append((byte_str(text, start, n)))
    return lines^


def _join_newline(parts: List[String]) -> String:
    var out = String("")
    for i in range(len(parts)):
        if i > 0:
            out += "\n"
        out += parts[i]
    return out^
