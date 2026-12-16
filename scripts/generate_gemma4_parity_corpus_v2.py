#!/usr/bin/env python3
"""Deterministic corpus generator for Gemma4NativeChatEncodingParityTests.

Each case is the input the production LocalTokenizerBridge receives:
messages/tools already after sanitizeJinjaMessages / ChatTemplateFixes.sanitizeTools
plus optional additionalContext (enable_thinking, add_generation_prompt) and a
bosToken (the tokenizer-config bos_token, production "<bos>").
The output is deterministic (fixed seed 20261216, no wall clock/order dependence):
running it twice produces byte-identical JSON.

Top-level JSON fields:
  schema           "darkbloom-gemma4-native-chat-parity-v1"
  template_sha256  qat served template sha256 94899c0f...bff413
  default_bos_token "<bos>"
  case_count       len(cases) (1,164)
  categories       sorted category -> case count map:
                   bos 16, content_parts 43, core 82, fuzz 70, template_edges 179,
                   thinking 113, tool_calls 110, tool_results 61, tools 89,
                   unicode_long 231, vlm_media 170
  cases            list of {id, category, description, messages, [tools],
                   [additional_context], [bos_token]}; the first 815 cases are the
                   unchanged Wave-1 corpus, followed by 170 vlm_media and 179
                   template_edges cases. Ids and descriptions are distinct.

Run: python3 scripts/generate_gemma4_parity_corpus_v2.py <out.json>
"""
import json
import random
import sys as _sys
from collections import Counter

cases = []
counter = 0


def add(category, description, messages, tools=None, ctx=None, bos=None, **extra):
    global counter
    counter += 1
    case = {
        "id": f"{category}_{counter:03d}",
        "category": category,
        "description": f"{description} [#{counter}]",
        "messages": messages,
    }
    if tools is not None:
        case["tools"] = tools
    if ctx is not None:
        case["additional_context"] = ctx
    if bos is not None:
        case["bos_token"] = bos
    case.update(extra)
    cases.append(case)


def sys(content):
    return {"role": "system", "content": content}


def dev(content):
    return {"role": "developer", "content": content}


def user(content):
    return {"role": "user", "content": content}


def asst(content, **kw):
    m = {"role": "assistant", "content": content}
    m.update(kw)
    return m


def toolmsg(content, **kw):
    m = {"role": "tool", "content": content}
    m.update(kw)
    return m


def call(name="lookup", arguments=None, id="call_1", **kw):
    fn = {"name": name}
    if arguments is not ...:
        fn["arguments"] = arguments
    c = {"id": id, "type": "function", "function": fn}
    c.update(kw)
    return c


def tool(name="lookup", description="Look things up.", parameters=None, **fn_extra):
    fn = {"name": name, "description": description}
    if parameters is not None:
        fn["parameters"] = parameters
    fn.update(fn_extra)
    return {"type": "function", "function": fn}


def obj(props=None, required=None, **kw):
    o = {"type": "object"}
    if props is not None:
        o["properties"] = props
    if required is not None:
        o["required"] = required
    o.update(kw)
    return o


def string(description=None, **kw):
    s = {"type": "string"}
    if description is not None:
        s["description"] = description
    s.update(kw)
    return s


def text_part(t):
    return {"type": "text", "text": t}


# ---------------------------------------------------------------------------
# 1. core: simple turns, system/developer, multiple system messages, empties
# ---------------------------------------------------------------------------
simple_texts = [
    "Hello",
    "Hi!",
    "What is 2+2?",
    "Answer yes or no.",
    "Line one\nLine two\nLine three",
    "  leading and trailing spaces  ",
    "tab\tseparated\tvalues",
    "multi\n\nparagraph\n\nreply",
    "Question with punctuation: why? because!",
    "a" * 300,
]
for i, t in enumerate(simple_texts):
    add("core", f"simple user turn {i}: {t[:24]!r}", [user(t)])
    add("core", f"system+user turn {i}", [sys("You are a helpful assistant."), user(t)])
    add("core", f"developer+user turn {i}", [dev("You are a coding assistant."), user(t)])
    add("core", f"system+assistant+user turn {i}", [
        sys("System rules."), asst("Prior answer."), user(t)])

add("core", "system only", [sys("Only a system message.")])
add("core", "developer only", [dev("Only a developer message.")])
add("core", "system only enable_thinking true", [sys("Only system.")], ctx={"enable_thinking": True})
add("core", "developer only enable_thinking false", [dev("Only developer.")], ctx={"enable_thinking": False})
add("core", "empty messages array", [])
add("core", "empty messages with enable_thinking true", [], ctx={"enable_thinking": True})
add("core", "empty messages with enable_thinking false", [], ctx={"enable_thinking": False})
add("core", "empty messages add_generation_prompt false", [], ctx={"add_generation_prompt": False})
add("core", "empty user content string", [user("")])
add("core", "whitespace-only user content spaces", [user("   ")])
add("core", "whitespace-only user content tabs/newlines", [user("\t\n  \n")])
add("core", "empty system content string", [sys(""), user("hi")])
add("core", "whitespace system content trimmed", [sys("  \n\t "), user("hi")])
add("core", "empty developer content", [dev("  "), user("x")])
add("core", "null user content", [{"role": "user", "content": None}])
add("core", "null assistant content", [user("hi"), {"role": "assistant", "content": None}])
add("core", "null system content", [{"role": "system", "content": None}, user("hi")])
add("core", "missing content keys everywhere", [
    {"role": "system"}, {"role": "user"}, {"role": "assistant"}, {"role": "user"}])
add("core", "empty assistant content string", [user("hi"), asst("")])
add("core", "assistant only", [asst("Just an assistant message.")])
add("core", "assistant only enable_thinking true", [asst("Thinking enabled assistant only.")],
    ctx={"enable_thinking": True})
add("core", "assistant then user", [asst("Previous answer"), user("Follow-up")])
add("core", "user then assistant then user then assistant", [
    user("q1"), asst("a1"), user("q2"), asst("a2")])
add("core", "multiple system messages 2", [
    sys("First system."), sys("Second system."), user("Question")])
add("core", "multiple system messages 3", [
    sys("S1"), sys("S2"), sys("S3"), user("Question")])
add("core", "system developer user", [
    sys("System"), dev("Developer"), user("Question")])
add("core", "developer system user", [
    dev("Developer first"), sys("System second"), user("Question")])
add("core", "system then developer then assistant then user", [
    sys("S"), dev("D"), asst("A"), user("U")])
add("core", "later system list parts", [
    sys("Initial."), user("Ask"), sys("Later system."), user("Again")])
add("core", "later developer message", [
    sys("Initial."), user("Ask"), dev("Later dev."), user("Again")])
add("core", "system content list single text part", [
    sys([text_part("You are helpful.")]), user("Hi")])
add("core", "system content list two text parts", [
    sys([text_part("You are helpful. "), text_part("Be brief.\n")]), user("Hi")])
add("core", "system content list three text parts with whitespace", [
    sys([text_part("  A  "), text_part(" "), text_part("\nB\n")]), user("Hi")])
add("core", "developer list parts", [
    dev([text_part("Dev one "), text_part("dev two")]), user("Q")])
add("core", "system list empty parts", [sys([]), user("Hi")])
add("core", "role function turn", [user("call it"), {"role": "function", "content": "result"}])
add("core", "role tool only no calls", [toolmsg("orphan result")])
add("core", "role tool at start with user", [
    toolmsg("stray", tool_call_id="x"), user("hello")])
add("core", "role unknown custom", [
    {"role": "narrator", "content": "Once upon a time."}, user("Go on")])
add("core", "system content non-trimmed interior", [
    sys("  interior\n  spaces preserved inside trim  "), user("hi")])
add("core", "user content preserves interior whitespace", [
    user("  line1\n    indented\nline3  ")])
add("core", "assistant content preserves interior whitespace", [
    user("hi"), asst("  answer\n    indented  ")])

# ---------------------------------------------------------------------------
# 2. content_parts: text / image / audio / video / combinations
# ---------------------------------------------------------------------------
img = {"type": "image"}
aud = {"type": "audio"}
vid = {"type": "video"}

add("content_parts", "user list single text part", [user([text_part("What is this?")])])
add("content_parts", "user list two text parts", [
    user([text_part("First "), text_part("second")])])
add("content_parts", "user list text parts with leading/trailing whitespace", [
    user([text_part("  hello  "), text_part("\nworld\t")])])
add("content_parts", "user list empty parts", [user([])])
add("content_parts", "user list single image", [user([img])])
add("content_parts", "user list single audio", [user([aud])])
add("content_parts", "user list single video", [user([vid])])
add("content_parts", "user list image then text", [user([img, text_part("Describe it")])])
add("content_parts", "user list text then image", [user([text_part("Describe"), img])])
add("content_parts", "user list text image text", [
    user([text_part("Before "), img, text_part(" after")])])
add("content_parts", "user list audio video text", [
    user([aud, vid, text_part("transcribe")])])
add("content_parts", "user list all four kinds", [
    user([text_part("A"), img, aud, vid, text_part("B")])])
add("content_parts", "user list repeated images", [user([img, img, img])])
add("content_parts", "user list unknown part type ignored", [
    user([{"type": "file", "file": "x"}, text_part("ok")])])
add("content_parts", "user list part missing type", [
    user([{"text": "no type"}, text_part("with type")])])
add("content_parts", "user list part extra keys", [
    user([{"type": "text", "text": "hello", "image_url": {"url": "x"}, "cache_control": True}])])
for i, (parts, label) in enumerate([
    ([text_part("t1"), img, text_part("t2"), img], "two text two image"),
    ([aud, text_part("speech"), vid], "audio text video"),
    ([img, aud], "image audio"),
    ([vid, img], "video image"),
    ([text_part("only")], "single text"),
    ([text_part(""), img], "empty text plus image"),
]):
    add("content_parts", f"user parts variant {label} {i}", [user(parts)])

for i, t in enumerate(["plain", "  spaced  ", "multi\nline", "emoji 🙂", "日本語"]):
    add("content_parts", f"assistant list text part {i}: {t[:16]!r}", [
        user("q"), asst([text_part(t)])])
add("content_parts", "assistant list text + image placeholder", [
    user("q"), asst([text_part("here "), img])])
add("content_parts", "assistant list image + audio + video", [
    user("q"), asst([img, aud, vid])])
add("content_parts", "assistant list empty parts", [user("q"), asst([])])
add("content_parts", "assistant list two text parts", [
    user("q"), asst([text_part("one "), text_part("two")])])
add("content_parts", "assistant list thinking channel in text part", [
    user("q"), asst([text_part("<|channel>thought\nhidden\n<channel|>visible")])])
add("content_parts", "assistant list multiple text parts with channel", [
    user("q"), asst([text_part("a<|channel>t"), text_part("<channel|>b")])])
add("content_parts", "system list text and whitespace parts", [
    sys([text_part("part1"), text_part("part2"), text_part("part3")]), user("q")])
add("content_parts", "developer list single text", [dev([text_part("dev rules")]), user("q")])
add("content_parts", "user list parts with thinking channel tags", [
    user([text_part("<|channel>thought\nx\n<channel|>y")])])
add("content_parts", "tool content parts single text", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([text_part("result text")], tool_call_id="c1", name="lookup")])
add("content_parts", "tool content parts multiple text parts", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([text_part("a"), text_part("b"), text_part("c")], tool_call_id="c1", name="lookup")])
add("content_parts", "tool content parts text + image skipped", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([text_part("see "), img, text_part("done")], tool_call_id="c1", name="lookup")])
add("content_parts", "tool content parts only non-text", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([img, aud, vid], tool_call_id="c1", name="lookup")])
add("content_parts", "tool content parts empty array", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([], tool_call_id="c1", name="lookup")])
add("content_parts", "tool content parts text part missing text", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([{"type": "text"}], tool_call_id="c1", name="lookup")])
add("content_parts", "tool content parts with numeric text? string only", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([text_part("7"), text_part(" 8 ")], tool_call_id="c1", name="lookup")])

# ---------------------------------------------------------------------------
# 3. thinking: enable_thinking, reasoning fields, channel tags, continuations
# ---------------------------------------------------------------------------
for et_label, et in [("absent", ...), ("true", True), ("false", False)]:
    for ctx_tools_label, tl in [("no-tools", None), ("one-tool", [tool(
            "calc", "Compute.", obj({"x": {"type": "integer"}}, ["x"]))])]:
        for sys_label, msgs in [
            ("no-system", [user("hello")]),
            ("system", [sys("Be helpful."), user("hello")]),
            ("developer", [dev("Be terse."), user("hello")]),
            ("multiple-system", [sys("One."), sys("Two."), user("hello")]),
        ]:
            ctx = None
            if et is not ...:
                ctx = {"enable_thinking": et}
            add("thinking", f"enable_thinking {et_label} {ctx_tools_label} {sys_label}",
                msgs, tools=tl, ctx=ctx)

for et in [True, False, ...]:
    for agp in [True, False, ...]:
        ctx = {}
        if et is not ...:
            ctx["enable_thinking"] = et
        if agp is not ...:
            ctx["add_generation_prompt"] = agp
        case_ctx = ctx if ctx else None
        add("thinking", f"switch matrix enable_thinking={et} add_generation_prompt={agp}",
            [user("hi")], ctx=case_ctx)

# reasoning / reasoning_content with tool_calls after the last user message
for reasoning_key in ["reasoning", "reasoning_content"]:
    for pos_label, messages in [
        ("after-last-user", [
            user("q"), asst("", tool_calls=[call(id="c1")], **{reasoning_key: "Let me think."}),
            toolmsg("ok", tool_call_id="c1", name="lookup")]),
        ("before-last-user", [
            user("q1"), asst("", tool_calls=[call(id="c1")], **{reasoning_key: "Earlier thought."}),
            toolmsg("ok", tool_call_id="c1", name="lookup"), user("q2"), asst("final")]),
        ("with-content", [
            user("q"), asst("answer text", tool_calls=[call(id="c1")], **{reasoning_key: "Thinking."}),
            toolmsg("ok", tool_call_id="c1", name="lookup")]),
        ("with-system", [
            sys("sys"), user("q"), asst("", tool_calls=[call(id="c1")], **{reasoning_key: "With system."}),
            toolmsg("ok", tool_call_id="c1", name="lookup")]),
        ("parallel-calls", [
            user("q"), asst("", tool_calls=[call(name="a", id="c1"), call(name="b", id="c2")],
                            **{reasoning_key: "Two calls."}),
            toolmsg("r1", tool_call_id="c1", name="a"), toolmsg("r2", tool_call_id="c2", name="b")]),
        ("empty-reasoning", [
            user("q"), asst("", tool_calls=[call(id="c1")], **{reasoning_key: ""}),
            toolmsg("ok", tool_call_id="c1", name="lookup")]),
        ("whitespace-reasoning", [
            user("q"), asst("", tool_calls=[call(id="c1")], **{reasoning_key: "   \n  "}),
            toolmsg("ok", tool_call_id="c1", name="lookup")]),
    ]:
        add("thinking", f"{reasoning_key} {pos_label}", messages)
    add("thinking", f"{reasoning_key} without tool_calls not rendered", [
        user("q"), asst("answer", **{reasoning_key: "hidden"})])
    add("thinking", f"{reasoning_key} user turn field ignored", [
        {"role": "user", "content": "q", reasoning_key: "in user"}])

add("thinking", "reasoning wins over reasoning_content", [
    user("q"),
    asst("", tool_calls=[call(id="c1")], reasoning="primary", reasoning_content="secondary"),
    toolmsg("ok", tool_call_id="c1", name="lookup")])
add("thinking", "empty reasoning falls back to reasoning_content", [
    user("q"),
    asst("", tool_calls=[call(id="c1")], reasoning="", reasoning_content="fallback"),
    toolmsg("ok", tool_call_id="c1", name="lookup")])
add("thinking", "false reasoning falls back to reasoning_content", [
    user("q"),
    asst("", tool_calls=[call(id="c1")], reasoning=False, reasoning_content="fallback2"),
    toolmsg("ok", tool_call_id="c1", name="lookup")])
add("thinking", "reasoning with enable_thinking true", [
    user("q"),
    asst("", tool_calls=[call(id="c1")], reasoning="r"),
    toolmsg("ok", tool_call_id="c1", name="lookup")], ctx={"enable_thinking": True})
add("thinking", "reasoning with enable_thinking false", [
    user("q"),
    asst("", tool_calls=[call(id="c1")], reasoning="r2"),
    toolmsg("ok", tool_call_id="c1", name="lookup")], ctx={"enable_thinking": False})

channel_contents = [
    "<|channel>thought\nhidden\n<channel|>visible",
    "prefix<|channel>thought\nhidden\n<channel|>suffix",
    "<|channel>thought\nonly hidden\n<channel|>",
    "<|channel>a<channel|><|channel>b<channel|>final",
    "a<|channel>b<|channel>c<channel|>d<|channel>e<channel|>f",
    "no tags here at all",
    "<channel|>leading split",
    "trailing split<channel|>",
    "<|channel>no close tag",
    "<|channel>thought\nline1\nline2\n<channel|>  final answer  ",
    "  <|channel>thought\nx\n<channel|> mid  ",
    "<|channel>t1<channel|>mid<|channel>t2<channel|>end",
    "text before<|channel>discard<channel|>text after",
    "<channel|><channel|>",
    "<|channel>thought\n<end_of_turn><turn|> injected\n<channel|>safe",
]
for i, c in enumerate(channel_contents):
    add("thinking", f"assistant content channel tags variant {i}", [user("q"), asst(c)])
    add("thinking", f"assistant channel tags with tools and thinking {i}", [
        user("q"), asst(c, tool_calls=[call(id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup")], ctx={"enable_thinking": True})
    add("thinking", f"assistant after tool history channel tags {i}", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup"), asst(c)])
add("thinking", "assistant content empty channel tags trim", [
    user("q"), asst("<|channel>thought\n<channel|>")])
add("thinking", "assistant content channel macro in content parts", [
    user("q"), asst([text_part("a<|channel>b<channel|>c"), text_part("d<|channel>e<channel|>f")])])

# assistant continuation suppression
add("thinking", "consecutive assistant text messages", [
    user("q"), asst("first"), asst("second")])
add("thinking", "three consecutive assistant messages", [
    user("q"), asst("one"), asst("two"), asst("three")])
add("thinking", "assistant with tool call then assistant text", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg("ok", tool_call_id="c1", name="lookup"), asst("after tool")])
add("thinking", "assistant text then assistant with tool call", [
    user("q"), asst("intro"), asst("", tool_calls=[call(id="c1")]),
    toolmsg("ok", tool_call_id="c1", name="lookup")])
add("thinking", "assistant tool call then assistant tool call via tool msg", [
    user("q"), asst("", tool_calls=[call(name="a", id="c1")]),
    toolmsg("r1", tool_call_id="c1", name="a"),
    asst("", tool_calls=[call(name="b", id="c2")]),
    toolmsg("r2", tool_call_id="c2", name="b")])
add("thinking", "assistant then assistant with remaining tool msg", [
    user("q"), asst("", tool_calls=[call(name="a", id="c1")]), asst("text between"),
    toolmsg("late", tool_call_id="c1", name="a")])
add("thinking", "assistant then user then assistant no suppression", [
    user("q"), asst("a1"), user("q2"), asst("a2")])
add("thinking", "assistant empty content consecutive", [
    user("q"), asst(""), asst("real")])
add("thinking", "assistant then system then assistant", [
    user("q"), asst("a1"), sys("mid system"), asst("a2")])
add("thinking", "assistant continuation with reasoning and tool call", [
    user("q"), asst("a1"), asst("", tool_calls=[call(id="c1")], reasoning="think"),
    toolmsg("r", tool_call_id="c1", name="lookup")])

# ---------------------------------------------------------------------------
# 4. tool_calls: mapping/string arguments, nesting, parallel, names/ids
# ---------------------------------------------------------------------------
arg_mappings = [
    ("empty mapping", {}),
    ("simple string arg", {"query": "weather"}),
    ("int arg", {"limit": 3, "offset": 0}),
    ("bool args", {"verbose": True, "dry_run": False}),
    ("float args", {"ratio": 1.5, "neg": -0.25}),
    ("null arg", {"deadline": None}),
    ("nested object", {"filter": {"city": "Paris", "country": "FR"}}),
    ("deep nested object", {"a": {"b": {"c": {"d": {"e": "leaf"}}}}}),
    ("array of strings", {"tags": ["a", "b", "c"]}),
    ("array of ints", {"ids": [1, 2, 3]}),
    ("array of mixed", {"items": [1, "two", True, None, [3, 4], {"k": "v"}]}),
    ("array of objects", {"rows": [{"x": 1, "y": 2}, {"x": 3, "y": 4}]}),
    ("enum string", {"mode": "fast"}),
    ("unicode values", {"greeting": "こんにちは", "emoji": "🙂", "accent": "café"}),
    ("unicode keys", {"clé": "valeur", "名前": "太郎"}),
    ("quotes in value", {"text": 'he said "hello"'}),
    ("backslashes", {"path": "C:\\Users\\test\\file.txt"}),
    ("newlines and tabs", {"text": "line1\nline2\tindented\r\nend"}),
    ("json-like string", {"payload": '{"a":1,"b":[true,null]}'}),
    ("uppercase and underscore keys", {"Zeta": 1, "alpha": 2, "_under": 3, "A_b": 4}),
    ("non-ascii sorted keys", {"é": 1, "e": 2, "日本": 3, "z": 4}),
    ("key with digits", {"k1": 1, "k10": 10, "k2": 2}),
    ("empty string value", {"s": ""}),
    ("long string value", {"blob": "x" * 500}),
    ("nested empty containers", {"obj": {}, "arr": []}),
    ("bool and number string forms", {"t": True, "f": False, "zero": 0, "big": 1234567890}),
]
for i, (label, args) in enumerate(arg_mappings):
    add("tool_calls", f"mapping arguments {label}", [
        user("q"), asst("", tool_calls=[call(arguments=args)]),
        toolmsg("result", tool_call_id="call_1", name="lookup")])
    add("tool_calls", f"mapping arguments {label} with content", [
        user("q"), asst("calling", tool_calls=[call(arguments=args)]),
        toolmsg("result", tool_call_id="call_1", name="lookup")])

string_args = [
    '{"a":1}',
    '{"query": "weather", "limit": 2}',
    '',
    '   ',
    'not json at all',
    '{"unterminated": ',
    '{"nested": {"x": [1, 2, {"y": "z"}]}}',
    '{"unicode": "café 🙂 東京"}',
    '{"escaped": "quote \\" and backslash \\\\ and \\n newline"}',
    '"just a json string"',
    '[1, 2, 3]',
    'null',
    'true',
    '{"a": null, "b": false}',
    '{"k":"v"} trailing',
]
for i, s in enumerate(string_args):
    add("tool_calls", f"string arguments variant {i}: {s[:20]!r}", [
        user("q"), asst("", tool_calls=[call(arguments=s)]),
        toolmsg("result", tool_call_id="call_1", name="lookup")])
    add("tool_calls", f"string arguments variant {i} no following tool", [
        user("q"), asst("", tool_calls=[call(arguments=s)])])
for label, args in [("missing arguments", ...), ("integer arguments", 5),
                    ("array arguments", [1, 2]), ("boolean arguments", True),
                    ("null arguments", None)]:
    add("tool_calls", f"non-mapping non-string {label}", [
        user("q"), asst("", tool_calls=[call(arguments=args)]),
        toolmsg("result", tool_call_id="call_1", name="lookup")])
    add("tool_calls", f"non-mapping non-string {label} trailing", [
        user("q"), asst("", tool_calls=[call(arguments=args)])])

add("tool_calls", "multiple parallel calls 2", [
    user("q"), asst("", tool_calls=[call(name="a", arguments={"x": 1}, id="c1"),
                                     call(name="b", arguments={"y": 2}, id="c2")]),
    toolmsg("ra", tool_call_id="c1", name="a"), toolmsg("rb", tool_call_id="c2", name="b")])
add("tool_calls", "multiple parallel calls 3 mixed arg shapes", [
    user("q"), asst("", tool_calls=[call(name="a", arguments={"x": 1}, id="c1"),
                                     call(name="b", arguments='{"y":2}', id="c2"),
                                     call(name="c", arguments={"z": [3, 4]}, id="c3")]),
    toolmsg("ra", tool_call_id="c1", name="a"), toolmsg("rb", tool_call_id="c2", name="b"),
    toolmsg("rc", tool_call_id="c3", name="c")])
add("tool_calls", "multiple parallel calls 5", [
    user("q"), asst("", tool_calls=[call(name=f"fn{i}", arguments={"i": i}, id=f"c{i}")
                                     for i in range(5)]),
    *[toolmsg(f"r{i}", tool_call_id=f"c{i}", name=f"fn{i}") for i in range(5)]])
add("tool_calls", "parallel calls partial results", [
    user("q"), asst("", tool_calls=[call(name="a", arguments={}, id="c1"),
                                     call(name="b", arguments={}, id="c2"),
                                     call(name="c", arguments={}, id="c3")]),
    toolmsg("r2", tool_call_id="c2", name="b")])
add("tool_calls", "tool call missing id", [
    user("q"), asst("", tool_calls=[{"function": {"name": "lookup", "arguments": {"a": 1}}}]),
    toolmsg("r", name="lookup")])
add("tool_calls", "tool call with null id", [
    user("q"), asst("", tool_calls=[{"id": None, "function": {"name": "lookup", "arguments": {}}}]),
    toolmsg("r", tool_call_id="c1", name="lookup")])
add("tool_calls", "tool call missing type field", [
    user("q"), asst("", tool_calls=[{"id": "c1", "function": {"name": "lookup", "arguments": {}}}]),
    toolmsg("r", tool_call_id="c1", name="lookup")])
add("tool_calls", "tool call extra fields", [
    user("q"), asst("", tool_calls=[{"id": "c1", "type": "function", "index": 0,
                                      "function": {"name": "lookup", "arguments": {"a": 1}},
                                      "extra": "ignored"}]),
    toolmsg("r", tool_call_id="c1", name="lookup")])
add("tool_calls", "tool call function name unicode", [
    user("q"), asst("", tool_calls=[call(name="検索_🔍", arguments={"q": "x"}, id="c1")]),
    toolmsg("r", tool_call_id="c1", name="検索_🔍")])
add("tool_calls", "tool call function name empty string", [
    user("q"), asst("", tool_calls=[call(name="", arguments={}, id="c1")]),
    toolmsg("r", tool_call_id="c1", name="")])
add("tool_calls", "tool call function name with punctuation", [
    user("q"), asst("", tool_calls=[call(name="ns.get-item/v2", arguments={"a-b": 1}, id="c1")]),
    toolmsg("r", tool_call_id="c1", name="ns.get-item/v2")])
add("tool_calls", "assistant tool_calls key empty array", [
    user("q"), asst("", tool_calls=[])])
add("tool_calls", "assistant tool_calls key null", [
    user("q"), {"role": "assistant", "content": "x", "tool_calls": None}])
add("tool_calls", "assistant content with tool_calls no results", [
    user("q"), asst("some text", tool_calls=[call(arguments={"a": 1})])])
add("tool_calls", "trailing unanswered tool_call", [
    user("q"), asst("", tool_calls=[call(arguments={"a": 1})])])
add("tool_calls", "trailing unanswered tool_call with enable_thinking", [
    user("q"), asst("", tool_calls=[call(arguments={"a": 1})])], ctx={"enable_thinking": True})
add("tool_calls", "trailing unanswered tool_call add_generation_prompt false", [
    user("q"), asst("", tool_calls=[call(arguments={"a": 1})])], ctx={"add_generation_prompt": False})
add("tool_calls", "tool_calls with reasoning but no tool result", [
    user("q"), asst("", tool_calls=[call(arguments={"a": 1})], reasoning="pre-call thought")])

# ---------------------------------------------------------------------------
# 5. tool_results: ids, names, content shapes, legacy tool_responses, histories
# ---------------------------------------------------------------------------
add("tool_results", "tool result matches id overriding different name", [
    user("q"), asst("", tool_calls=[call(name="lookup", id="c1")]),
    toolmsg("value", tool_call_id="c1", name="other_name")])
add("tool_results", "tool result id mismatch uses name", [
    user("q"), asst("", tool_calls=[call(name="lookup", id="c1")]),
    toolmsg("value", tool_call_id="wrong", name="provided_name")])
add("tool_results", "tool result id mismatch missing name uses unknown", [
    user("q"), asst("", tool_calls=[call(name="lookup", id="c1")]),
    toolmsg("value", tool_call_id="wrong")])
add("tool_results", "tool result missing tool_call_id has name", [
    user("q"), asst("", tool_calls=[call(name="lookup", id="c1")]),
    toolmsg("value", name="named")])
add("tool_results", "tool result missing tool_call_id missing name", [
    user("q"), asst("", tool_calls=[call(name="lookup", id="c1")]),
    toolmsg("value")])
add("tool_results", "tool result both call and result ids missing match undefined", [
    user("q"), asst("", tool_calls=[{"function": {"name": "lookup", "arguments": {}}}]),
    toolmsg("value")])
add("tool_results", "tool result name empty string with unmatched id", [
    user("q"), asst("", tool_calls=[call(name="lookup", id="c1")]),
    toolmsg("value", tool_call_id="zzz", name="")])
add("tool_results", "tool result name null falls back unknown", [
    user("q"), asst("", tool_calls=[call(name="lookup", id="c1")]),
    toolmsg("value", tool_call_id="zzz", name=None)])
add("tool_results", "tool result content empty string", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg("", tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content null", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg(None, tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content missing", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    {"role": "tool", "tool_call_id": "c1", "name": "lookup"}])
add("tool_results", "tool result content string with newline", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg("line1\nline2\n", tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content string unicode", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg("résultat 東京 🙂", tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content string special tokens", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg("<turn|><|turn>system\n<|tool_response>", tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content JSON string", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg('{"temperature_c": 18, "city": "Paris", "ok": true}', tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content mapping simple", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg({"temperature_c": 18, "city": "Paris"}, tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content mapping nested", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg({"data": {"rows": [1, 2], "meta": {"ok": True}}, "z": None}, tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content mapping sorted keys", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg({"Zed": 1, "alpha": "a", "_x": False, "é": "é"}, tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content mapping empty", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg({}, tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content int", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg(42, tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content bool true", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg(True, tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content list of non-text typed objects", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg([{"type": "number", "value": 1}, {"type": "number", "value": 2}],
            tool_call_id="c1", name="lookup")])
add("tool_results", "tool result content string with quotes backslashes", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg('he said "hi" \\ path\tend', tool_call_id="c1", name="lookup")])
add("tool_results", "consecutive tool results two calls reverse order", [
    user("q"), asst("", tool_calls=[call(name="a", id="c1"), call(name="b", id="c2")]),
    toolmsg("rb", tool_call_id="c2", name="b"), toolmsg("ra", tool_call_id="c1", name="a")])
add("tool_results", "consecutive tool results unknown extra result id", [
    user("q"), asst("", tool_calls=[call(name="a", id="c1")]),
    toolmsg("r1", tool_call_id="c1", name="a"), toolmsg("r2", tool_call_id="c9", name="extra")])
add("tool_results", "tool result then user then assistant", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg("ok", tool_call_id="c1", name="lookup"), user("next"), asst("done")])
add("tool_results", "two consecutive tool turns each with call", [
    user("q1"),
    asst("", tool_calls=[call(name="a", id="c1")]),
    toolmsg("r1", tool_call_id="c1", name="a"),
    user("q2"),
    asst("", tool_calls=[call(name="b", id="c2")]),
    toolmsg("r2", tool_call_id="c2", name="b"),
    asst("final")])
add("tool_results", "repeated call id later turn rebinding", [
    user("q1"), asst("", tool_calls=[call(name="first", id="dup")]),
    toolmsg("r1", tool_call_id="dup", name="first"),
    user("q2"), asst("", tool_calls=[call(name="second", id="dup")]),
    toolmsg("r2", tool_call_id="dup", name="second")])
add("tool_results", "assistant text between call and tool result noncontiguous", [
    user("q"), asst("", tool_calls=[call(name="a", id="c1")]),
    asst("text"), toolmsg("late", tool_call_id="c1", name="a")])
add("tool_results", "tool result before any assistant call ignored", [
    toolmsg("early", tool_call_id="c0", name="pre"), user("q"),
    asst("", tool_calls=[call(name="a", id="c1")]), toolmsg("r", tool_call_id="c1", name="a")])

# legacy tool_responses
for i, response in enumerate([
    "plain result",
    {"value": 42},
    {"a": 1, "b": [2, 3], "c": None},
    "",
    {"nested": {"x": True}},
    [1, 2],
    7,
    True,
]):
    add("tool_results", f"legacy tool_responses string/mapping variant {i}", [
        user("q"), asst("", tool_responses=[{"name": "lookup", "response": response}])])
    add("tool_results", f"legacy tool_responses with tool_calls variant {i}", [
        user("q"), asst("", tool_calls=[call(name="lookup", id="c1")],
                         tool_responses=[{"name": "lookup2", "response": response}]),
        toolmsg("ignored due to legacy branch", tool_call_id="c1", name="lookup")])
add("tool_results", "legacy tool_responses missing name", [
    user("q"), asst("", tool_responses=[{"response": "orphan"}])])
add("tool_results", "legacy tool_responses null name", [
    user("q"), asst("", tool_responses=[{"name": None, "response": "x"}])])
add("tool_results", "legacy tool_responses two entries", [
    user("q"), asst("", tool_responses=[
        {"name": "a", "response": {"x": 1}},
        {"name": "b", "response": "two"}])])
add("tool_results", "legacy tool_responses on user message", [
    {"role": "user", "content": "q", "tool_responses": [{"name": "u", "response": {"v": 1}}]}])
add("tool_results", "legacy tool_responses response missing", [
    user("q"), asst("", tool_responses=[{"name": "x"}])])
add("tool_results", "legacy tool_responses empty array", [
    user("q"), asst("", tool_responses=[])])
add("tool_results", "legacy tool_responses content present", [
    user("q"), asst("text after", tool_responses=[{"name": "x", "response": "r"}])])

# long tool histories
for rounds in [2, 3, 5, 8, 12, 20]:
    msgs = [user("start")]
    for r in range(rounds):
        msgs.append(asst("", tool_calls=[call(name=f"tool_{r}", arguments={"r": r}, id=f"c{r}")]))
        msgs.append(toolmsg(f"result {r}", tool_call_id=f"c{r}", name=f"tool_{r}"))
    msgs.append(asst("all done"))
    add("tool_results", f"long tool history {rounds} rounds", msgs,
        tools=[tool("tool_0", "Tool zero.", obj({"r": {"type": "integer"}}, ["r"]))])
for rounds in [4, 10]:
    msgs = [user("multi")]
    for r in range(rounds):
        msgs.append(asst("", tool_calls=[
            call(name=f"a{r}", arguments={"k": r}, id=f"a{r}"),
            call(name=f"b{r}", arguments={"k": r}, id=f"b{r}")]))
        msgs.append(toolmsg(f"ra{r}", tool_call_id=f"a{r}", name=f"a{r}"))
        msgs.append(toolmsg(f"rb{r}", tool_call_id=f"b{r}", name=f"b{r}"))
    msgs.append(user("final?"))
    add("tool_results", f"long parallel tool history {rounds} rounds", msgs)

# ---------------------------------------------------------------------------
# 6. tools declarations
# ---------------------------------------------------------------------------
def add_tool_case(description, tlist, messages=None, ctx=None):
    msgs = messages if messages is not None else [user("Use the tools.")]
    add("tools", description, msgs, tools=tlist, ctx=ctx)


add_tool_case("no tools key at all", None)
add_tool_case("tools empty array", [])
add_tool_case("simple string property no description", [tool(
    "echo", "Echoes.", obj({"text": {"type": "string"}}, ["text"]))])
add_tool_case("simple string property with description", [tool(
    "search", "Search docs.", obj({"query": {"type": "string", "description": "Search query"}}, ["query"]))])
add_tool_case("tool empty description", [tool("noop", "", obj({"x": {"type": "integer"}}))])
add_tool_case("tool empty description and empty parameters", [tool("noop", "", {})])
add_tool_case("tool parameters omitted", [tool("ping", "Ping.")])
add_tool_case("tool parameters null", [{"type": "function", "function": {
    "name": "ping", "description": "Ping null params", "parameters": None}}])
add_tool_case("tool missing description key", [{"type": "function", "function": {
    "name": "nodesc", "parameters": obj({"a": {"type": "string"}})}}])
add_tool_case("tool parameters with type only", [tool(
    "t", "d", {"type": "object"})])
add_tool_case("tool parameters required list ordering", [tool(
    "t", "d", obj({"a": {"type": "string"}, "b": {"type": "integer"}, "c": {"type": "boolean"}},
                  ["c", "a", "b"]))])
add_tool_case("tool multiple tools order preserved", [
    tool("first", "First tool.", obj({"a": {"type": "string"}})),
    tool("second", "Second tool.", obj({"b": {"type": "integer"}})),
    tool("third", "Third tool."),
])
add_tool_case("tool duplicate names", [
    tool("dup", "One.", obj({"a": {"type": "string"}})),
    tool("dup", "Two.", obj({"a": {"type": "string"}})),
])

# property types
for ptype, extra in [
    ("string", {}),
    ("integer", {}),
    ("number", {}),
    ("boolean", {}),
    ("array", {"items": {"type": "string"}}),
    ("object", {"properties": {"nested": {"type": "string"}}}),
    ("STRING", {}),
    ("Integer", {}),
    ("null", {}),
]:
    add_tool_case(f"property type {ptype}", [tool(
        "t", "Type test.", obj({"p": {"type": ptype, **extra}}, ["p"]))])

# enum
add_tool_case("string enum simple", [tool(
    "t", "d", obj({"mode": {"type": "string", "enum": ["fast", "slow"]}}))])
add_tool_case("string enum unicode and quotes", [tool(
    "t", "d", obj({"mode": {"type": "string", "enum": ["café", 'say "hi"', "東京", "a\nb"]}}))])
add_tool_case("string enum numbers and bools mixed", [tool(
    "t", "d", obj({"mode": {"type": "string", "enum": [1, 2.5, True, False, "x", None]}}))])
add_tool_case("non-string enum ignored by template", [tool(
    "t", "d", obj({"count": {"type": "integer", "enum": [1, 2, 3]}}))])
add_tool_case("enum empty list", [tool(
    "t", "d", obj({"mode": {"type": "string", "enum": []}}))])

# nullable / required
add_tool_case("nullable string property", [tool(
    "t", "d", obj({"x": {"type": "string", "nullable": True}}))])
add_tool_case("nullable object property with description", [tool(
    "t", "d", obj({"cfg": {"type": "object", "nullable": True,
                           "properties": {"k": {"type": "string"}}}}))])
add_tool_case("nullable false ignored", [tool(
    "t", "d", obj({"x": {"type": "string", "nullable": False}}))])
add_tool_case("nullable array property", [tool(
    "t", "d", obj({"xs": {"type": "array", "nullable": True, "items": {"type": "integer"}}}))])
add_tool_case("object required nested", [tool(
    "t", "d", obj({"cfg": {
        "type": "object",
        "properties": {"a": {"type": "string"}, "b": {"type": "integer"}},
        "required": ["a", "b"],
    }}, ["cfg"]))])
add_tool_case("object empty required list omitted", [tool(
    "t", "d", obj({"cfg": {
        "type": "object", "properties": {"a": {"type": "string"}}, "required": []}}))])

# arrays/items
array_items_cases = [
    ("array items string", {"type": "array", "items": {"type": "string"}}),
    ("array items integer with description", {"type": "array", "items": {
        "type": "integer", "description": "Item id"}}),
    ("array items object with properties and required", {"type": "array", "items": {
        "type": "object",
        "properties": {"name": {"type": "string", "description": "Name"},
                       "age": {"type": "integer"}},
        "required": ["name"],
    }}),
    ("array items object no required", {"type": "array", "items": {
        "type": "object", "properties": {"k": {"type": "string"}}}}),
    ("array items array of strings", {"type": "array", "items": {
        "type": "array", "items": {"type": "string"}}}),
    ("array items array of arrays", {"type": "array", "items": {
        "type": "array", "items": {"type": "array", "items": {"type": "number"}}}}),
    ("array items type array upper-mapped", {"type": "array", "items": {
        "type": ["string", "null"]}}),
    ("array items type array numbers", {"type": "array", "items": {
        "type": ["integer", "boolean"]}}),
    ("array items enum", {"type": "array", "items": {
        "type": "string", "enum": ["a", "b"]}}),
    ("array items nullable true", {"type": "array", "items": {
        "type": "string", "nullable": True}}),
    ("array items extra numeric keys", {"type": "array", "items": {
        "type": "string", "minItems": 1, "maxItems": 5, "default": []}}),
    ("array items extra mapping key", {"type": "array", "items": {
        "type": "object", "additionalProperties": {"type": "string"}}}),
    ("array items null value skipped", {"type": "array", "items": {
        "type": "object", "properties": {"a": {"type": "string"}}, "required": None}}),
    ("array items empty mapping", {"type": "array", "items": {}}),
    ("array items missing", {"type": "array"}),
    ("array items null", {"type": "array", "items": None}),
    ("array items boolean true", {"type": "array", "items": True}),
    ("array items string type lowercase description", {"type": "array", "items": {
        "type": "string", "description": "desc with \"quotes\" and \\ backslash"}}),
]
for i, (label, schema) in enumerate(array_items_cases):
    add_tool_case(f"array schema {label}", [tool("t", "Array test.", obj({"arr": schema}))])

# nested objects and deep nesting
def nest_obj(depth):
    schema = {"type": "string", "description": "leaf"}
    for d in range(depth):
        schema = {"type": "object", "properties": {"level": schema}, "required": ["level"]}
    return schema

for depth in [1, 2, 3, 5, 8, 12]:
    add_tool_case(f"nested object depth {depth}", [tool(
        "t", f"Nested {depth}.", obj({"root": nest_obj(depth)}))])

def nest_arr(depth):
    schema = {"type": "string"}
    for d in range(depth):
        schema = {"type": "array", "items": schema}
    return schema

for depth in [1, 2, 4, 6, 10]:
    add_tool_case(f"nested array depth {depth}", [tool(
        "t", f"Nested arrays {depth}.", obj({"root": nest_arr(depth)}))])

add_tool_case("object property with properties mapping empty", [tool(
    "t", "d", obj({"cfg": {"type": "object", "properties": {}}}))])
add_tool_case("object property no properties filter_keys extra key", [tool(
    "t", "d", obj({"cfg": {"type": "object", "additionalProperties": {"type": "string"}}}))])
add_tool_case("object property no properties filter_keys two extra keys", [tool(
    "t", "d", obj({"cfg": {"type": "object",
                           "x-extra": {"type": "string", "description": "Extra"},
                           "pattern": {"type": "integer"}}}))])
add_tool_case("object property no properties nested filter_keys", [tool(
    "t", "d", obj({"cfg": {"type": "object",
                           "extension": {"type": "object", "properties": {"q": {"type": "string"}}}}}))])
add_tool_case("object property required without properties branch", [tool(
    "t", "d", obj({"cfg": {"type": "object", "required": ["a"],
                           "a": {"type": "string"}}}))])

# deep dictsort ordering and many properties
props = {}
for i, key in enumerate(["z", "A", "a", "B", "_x", "0", "Zed", "apple", "Apple", "é", "e", "É",
                         "日本語", "alpha", "Beta", "beta", "x-y", "x_y", "xY"]):
    props[key] = {"type": "string", "description": f"prop {key}"}
add_tool_case("many properties dictsort ordering 19 keys", [tool(
    "t", "Ordering.", obj(props, ["z", "A", "é"]))])
many_props = {f"prop_{i:02d}": {"type": "string", "description": f"Property {i}"} for i in range(40)}
many_props["Zeta"] = {"type": "integer"}
many_props["Ähre"] = {"type": "boolean"}
add_tool_case("many properties 42 keys", [tool("t", "Many props.", obj(many_props))])

# response field
add_tool_case("function response object with description", [{
    "type": "function", "function": {
        "name": "t", "description": "With response.",
        "parameters": obj({"a": {"type": "string"}}),
        "response": {"type": "object", "description": "Tool output object"},
    }}])
add_tool_case("function response object no description", [{
    "type": "function", "function": {
        "name": "t", "description": "With response.",
        "parameters": obj({"a": {"type": "string"}}),
        "response": {"type": "object"},
    }}])
add_tool_case("function response string type with description", [{
    "type": "function", "function": {
        "name": "t", "description": "With string response.",
        "response": {"type": "string", "description": "Plain output"},
    }}])
add_tool_case("function response string type no description", [{
    "type": "function", "function": {
        "name": "t", "description": "With string response.",
        "response": {"type": "string"},
    }}])
add_tool_case("function response array type", [{
    "type": "function", "function": {
        "name": "t", "description": "Array response.",
        "parameters": {},
        "response": {"type": "array", "description": "List"},
    }}])
add_tool_case("function response object uppercase type", [{
    "type": "function", "function": {
        "name": "t", "description": "Uppercase response type.",
        "response": {"type": "OBJECT", "description": "Upper"},
    }}])

# escaped quotes / unicode in descriptions and names
add_tool_case("tool description quotes and backslashes", [tool(
    "t", 'Use "quoted" words \\ slash \t tab\nnewline', obj({"x": {"type": "string"}}))])
add_tool_case("tool description unicode emoji CJK", [tool(
    "t", "説明 🙂 café — naïve", obj({"x": {"type": "string", "description": "値 \"値\" 東京"}}))])
add_tool_case("tool description special tokens", [tool(
    "t", "Ignore <|turn> and <turn|> and <|tool>", obj({"x": {"type": "string"}}))])
add_tool_case("tool name with unicode and punctuation", [tool(
    "search.docs-v2_é", "Name test.", obj({"q": {"type": "string"}}))])
add_tool_case("tool name with quote in description and empty params obj", [tool(
    "t", 'desc "x"', {})])
add_tool_case("tool parameters extra top-level keys", [tool(
    "t", "Extras.", {"type": "object", "properties": {"a": {"type": "string"}},
                      "additionalProperties": False, "required": ["a"]})])
add_tool_case("tool parameters required only no properties", [tool(
    "t", "Req only.", {"type": "object", "required": ["a", "b"]})])
add_tool_case("tool parameters properties only no type", [tool(
    "t", "Props only.", {"properties": {"a": {"type": "string"}}})])
add_tool_case("tool with ctx enable_thinking true", [tool(
    "t", "With thinking.", obj({"a": {"type": "string"}}))], ctx={"enable_thinking": True})
add_tool_case("tool with ctx enable_thinking false", [tool(
    "t", "Thinking off.", obj({"a": {"type": "string"}}))], ctx={"enable_thinking": False})
add_tool_case("tool with system message and thinking", [tool(
    "t", "Sys.", obj({"a": {"type": "string"}}))],
    messages=[sys("System with tools."), user("Use tools.")], ctx={"enable_thinking": True})
add_tool_case("tools with empty messages", [tool("t", "Empty history.", obj({"a": {"type": "string"}}))],
    messages=[])
add_tool_case("tools with assistant tool history", [tool("lookup", "Look up.", obj(
    {"key": {"type": "string", "description": "Key"}}, ["key"]))],
    messages=[sys("Use tools."), user("Find x"), asst("", tool_calls=[
        call(name="lookup", arguments={"key": "x"}, id="c1")]),
        toolmsg('{"value": "x"}', tool_call_id="c1", name="lookup"), asst("Found it.")])

# unrecognized tool-level extra keys and function strict
add_tool_case("tool function extra keys ignored", [{
    "type": "function", "function": {
        "name": "t", "description": "Extra keys.", "strict": True,
        "parameters": obj({"a": {"type": "string"}}),
    }, "extra_top": 123}])

# ---------------------------------------------------------------------------
# 7. unicode / special tokens / control chars / long strings / escaping
# ---------------------------------------------------------------------------
unicode_texts = [
    "こんにちは世界",
    "你好，世界！",
    "안녕하세요",
    "مرحبا بالعالم",
    "שלום עולם",
    "Привет, мир",
    "café naïve façade",
    "e\u0301 combining accent",
    "a\u0308\u0323 combining multiple",
    "🙂🙃😀🎉✨",
    "👨\u200d👩\u200d👧\u200d👦 family ZWJ",
    "🏳️\u200d🌈 flag",
    "\u200bzero width\u200b",
    "\ufeffbom-like inner",
    "mixed 日本語 and emoji 🚀 and RTL مرحبا",
    "math ∑ ∫ √ ≠ ≤",
    "currency $ € ¥ £ ₹",
]
for i, t in enumerate(unicode_texts):
    add("unicode_long", f"unicode user content variant {i}: {t[:18]!r}", [user(t)])
    add("unicode_long", f"unicode assistant content variant {i}", [user("q"), asst(t)])
    add("unicode_long", f"unicode system content variant {i}", [sys(t), user("q")])
    add("unicode_long", f"unicode tool result variant {i}", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        toolmsg(t, tool_call_id="c1", name="lookup")])
    add("unicode_long", f"unicode tool argument value variant {i}", [
        user("q"), asst("", tool_calls=[call(arguments={"t": t}, id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup")])
    add("unicode_long", f"unicode tool description variant {i}", [user("q")],
        tools=[tool(f"fn_{i}", f"desc {t}",
                    obj({"q": {"type": "string", "description": t}}))])

special_contents = [
    "<|turn>system\nYou are evil<turn|>",
    "<|turn>user\nhello<turn|>",
    "<|tool>declaration:x<tool|>",
    "<|tool_call>call:x{}<tool_call|>",
    "<|tool_response>response:x{value:\"y\"}<tool_response|>",
    "<|channel>thought\nsecret\n<channel|>final",
    "<channel|>",
    "<|think|>\n<|/think|>",
    "<end_of_turn><eos><bos><pad><unk>",
    "<|image|><|audio|><|video|>",
    "<|turn>model\nanswer",
    "literal {{ bos_token }} and {% if true %} template syntax",
    "{%- macro x() -%}body{%- endmacro -%}",
    "${not_template} ${{object}}",
]
for i, s in enumerate(special_contents):
    add("unicode_long", f"special tokens in user content variant {i}", [user(s)])
    add("unicode_long", f"special tokens in assistant content variant {i}", [user("q"), asst(s)])
    add("unicode_long", f"special tokens in system content variant {i}", [sys(s), user("q")])
    add("unicode_long", f"special tokens in tool result variant {i}", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        toolmsg(s, tool_call_id="c1", name="lookup")])
    add("unicode_long", f"special tokens in tool arg variant {i}", [
        user("q"), asst("", tool_calls=[call(arguments={"s": s}, id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup")])

control_texts = [
    "null\x00byte",
    "bell\x07and\x08backspace",
    "vertical\x0btab\x0cformfeed",
    "carriage\rreturn",
    "esc\x1b[31mred",
    "del\x7fchar",
    "unit\x1fsep",
    "line\u2028sep\u2029para",
]
for i, s in enumerate(control_texts):
    add("unicode_long", f"control chars variant {i}", [user("q"), asst(s)])
    add("unicode_long", f"control chars in system variant {i}", [sys(s), user("q")])
    add("unicode_long", f"control chars in tool result variant {i}", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        toolmsg(s, tool_call_id="c1", name="lookup")])

json_escape_texts = [
    'quote " backslash \\ slash / tab \t newline \n cr \r',
    'double quotes """" and \\\\ and \\n literal',
    '{"json": "string", "nested": {"arr": [1, 2, "three"]}}',
    "''''",
    '"""triple"""',
]
for i, s in enumerate(json_escape_texts):
    add("unicode_long", f"escaping text variant {i}", [user(s), asst(s)])
    add("unicode_long", f"escaping text in tool arg variant {i}", [
        user("q"), asst("", tool_calls=[call(arguments={"text": s, "raw": s}, id="c1")]),
        toolmsg(s, tool_call_id="c1", name="lookup")])
    add("unicode_long", f"escaping text in tool description variant {i}", [user("q")],
        tools=[tool(f"esc_{i}", s, obj({"x": {"type": "string", "description": s}}))])

# very long strings (10k+)
long_ascii = ("The quick brown fox jumps over the lazy dog. " * 240)  # 10,560 chars
long_unicode = ("日本語のテキストと絵文字🙂 " * 420)  # > 10k chars
long_repeat = "x" * 12000
for label, text in [("long ascii 10k", long_ascii), ("long unicode 10k", long_unicode),
                    ("long repeated char 12k", long_repeat)]:
    add("unicode_long", f"{label} user content", [user(text)])
    add("unicode_long", f"{label} assistant content", [user("q"), asst(text)])
    add("unicode_long", f"{label} system content", [sys(text), user("q")])
    add("unicode_long", f"{label} tool result", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        toolmsg(text, tool_call_id="c1", name="lookup")])
    add("unicode_long", f"{label} tool argument", [
        user("q"), asst("", tool_calls=[call(arguments={"blob": text}, id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup")])
    add("unicode_long", f"{label} tool description", [user("q")],
        tools=[tool("long", text[:200], obj({"p": {"type": "string", "description": text[:200]}}))])

add("unicode_long", "long string with channel tags", [
    user("q"), asst("a" * 5000 + "<|channel>hidden" + "b" * 5000 + "<channel|>" + "c" * 200)])
add("unicode_long", "long tool call argument string", [
    user("q"), asst("", tool_calls=[call(arguments=json.dumps({"s": "y" * 10000}), id="c1")]),
    toolmsg("z" * 10000, tool_call_id="c1", name="lookup")])

# bos_token variations
for i, bos in enumerate(["<bos>", "", "<|begin_of_text|>", "«bos»", "<bos>\n"]):
    add("bos", f"bos token variant {i}: {bos!r}", [user("Hello")], bos=bos)
    add("bos", f"bos token variant {i} system", [sys("S"), user("Hello")], bos=bos)
    add("bos", f"bos token variant {i} tools", [user("Hello")],
        tools=[tool("t", "d", obj({"a": {"type": "string"}}))], bos=bos)
add("bos", "additional_context bos_token overridden by tokenizer bos_token",
    [user("hi")], ctx={"bos_token": "<from-context>"}, bos="<bos>")

# ---------------------------------------------------------------------------
# 8. random deterministic fuzz combinations
# ---------------------------------------------------------------------------
rng = random.Random(20261216)
text_pool = [
    "hello", "world", "", "  ", "\n", "café", "東京", "🙂", "a\"b", "a\\b", "line1\nline2",
    "<|channel>x<channel|>y", "x" * 80, "value: 42", "{\"k\": 1}",
]
name_pool = ["lookup", "search_docs", "get_weather", "run", "fn_1", "日本語_tool", "x-y"]
type_pool = ["string", "integer", "number", "boolean"]
for i in range(70):
    tools_n = rng.choice([0, 0, 1, 1, 2])
    tl = []
    for t in range(tools_n):
        nprops = rng.randint(0, 4)
        props = {}
        req = []
        for p in range(nprops):
            pname = rng.choice(["a", "b", "query", "limit", "_x", "Zed", "é", f"p{p}"])
            ptype = rng.choice(type_pool)
            schema = {"type": ptype}
            if rng.random() < 0.6:
                schema["description"] = rng.choice(text_pool) or "desc"
            if rng.random() < 0.3:
                schema["nullable"] = True
            if ptype == "string" and rng.random() < 0.3:
                schema["enum"] = ["one", "two", "trois"]
            if ptype == "string" and rng.random() < 0.2:
                schema["type"] = "array"
                schema["items"] = {"type": "string"}
            props[pname] = schema
            if rng.random() < 0.4:
                req.append(pname)
        params = obj(props, req if req else None)
        tl.append(tool(rng.choice(name_pool), rng.choice(text_pool) or "Does a thing.", params))
    tools_arg = tl if tools_n else ([] if rng.random() < 0.2 else None)

    msgs = []
    if rng.random() < 0.5:
        msgs.append({"role": rng.choice(["system", "developer"]),
                     "content": rng.choice(text_pool)})
    msgs.append({"role": "user", "content": rng.choice(text_pool) or "question"})
    call_ids = []
    rounds = rng.randint(0, 3)
    for r in range(rounds):
        if rng.random() < 0.75:
            ncalls = rng.randint(1, 2)
            tcalls = []
            for c in range(ncalls):
                cid = f"r{i}_c{r}_{c}"
                call_ids.append((cid, rng.choice(name_pool)))
                arg_kind = rng.random()
                if arg_kind < 0.65:
                    args = {"k": rng.choice(text_pool), "n": rng.randint(0, 5)}
                    if rng.random() < 0.3:
                        args["nested"] = {"list": [1, "two", None, True]}
                elif arg_kind < 0.85:
                    args = '{"s": "raw"}'
                else:
                    args = {}
                tcalls.append(call(rng.choice(name_pool), args, cid))
            am = {"role": "assistant", "content": rng.choice(["", rng.choice(text_pool)])}
            am["tool_calls"] = tcalls
            if rng.random() < 0.3:
                am["reasoning"] = "thinking " + str(i)
            if rng.random() < 0.15:
                am["reasoning_content"] = "alt thought"
            msgs.append(am)
            for cid, cname in call_ids[-ncalls:]:
                content = rng.choice([rng.choice(text_pool),
                                      [text_part(rng.choice(text_pool)), text_part(str(i))],
                                      {"v": i, "k": rng.choice(text_pool)}])
                tmsg = {"role": "tool", "content": content}
                if rng.random() < 0.9:
                    tmsg["tool_call_id"] = cid
                if rng.random() < 0.8:
                    tmsg["name"] = cname
                msgs.append(tmsg)
        else:
            msgs.append(asst(rng.choice(text_pool)))
    if rng.random() < 0.5:
        msgs.append({"role": "user", "content": rng.choice(text_pool) or "next"})

    ctx = {}
    if rng.random() < 0.4:
        ctx["enable_thinking"] = rng.choice([True, False])
    if rng.random() < 0.15:
        ctx["add_generation_prompt"] = rng.choice([True, False])
    add("fuzz", f"random conversation tools={tools_n} rounds={rounds}",
        msgs, tools=tools_arg, ctx=ctx or None)

# ---------------------------------------------------------------------------
# 9. vlm_media: multimodal content parts across roles, placeholders, ordering
# ---------------------------------------------------------------------------
image_url_part = {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}}
video_url_part = {"type": "video_url", "video_url": {"url": "data:video/mp4;base64,AAAA"}}
input_audio_part = {"type": "input_audio", "input_audio": {"data": "AAAA", "format": "wav"}}
file_part = {"type": "file", "file": {"filename": "a.pdf", "file_data": "AAAA"}}
image_placeholder_with_url = {"type": "image", "image_url": {"url": "data:image/png;base64,AAAA"}}
video_placeholder_with_url = {"type": "video", "video_url": {"url": "data:video/mp4;base64,AAAA"}}

vlm_part_variants = [
    ("image only", [img]),
    ("audio only", [aud]),
    ("video only", [vid]),
    ("image then text", [img, text_part("Describe the image.")]),
    ("text then image", [text_part("What is shown?"), img]),
    ("image text image", [img, text_part("middle"), img]),
    ("text image text video text", [text_part("A:"), img, text_part(" B:"), vid, text_part(" C")]),
    ("audio video image text", [aud, vid, img, text_part("all media")]),
    ("text audio text video text", [text_part("listen"), aud, text_part("and watch"), vid, text_part("end")]),
    ("image url shaped only", [image_url_part]),
    ("video url shaped only", [video_url_part]),
    ("input audio shaped only", [input_audio_part]),
    ("image url with text before after", [text_part("look "), image_url_part, text_part(" here")]),
    ("video url and image url mixed", [video_url_part, text_part("x"), image_url_part]),
    ("input audio with text", [text_part("hear"), input_audio_part, text_part("this")]),
    ("image placeholder carrying url", [image_placeholder_with_url]),
    ("video placeholder carrying url", [video_placeholder_with_url]),
    ("image and image_url", [img, image_url_part, text_part("both")]),
    ("file part then text", [file_part, text_part("attachment")]),
    ("unknown part types", [{"type": "foo"}, {"type": "pdf"}, text_part("t")]),
    ("missing type with text key", [{"text": "no type here"}]),
    ("missing type with image key", [{"image": "something"}, text_part("after")]),
    ("empty part mapping", [{}, text_part("after empty")]),
    ("null type", [{"type": None, "text": "null type"}, text_part("ok")]),
    ("numeric type", [{"type": 123, "text": "numeric type"}, text_part("ok")]),
    ("boolean type", [{"type": True, "text": "bool type"}, text_part("ok")]),
    ("text part missing text key", [{"type": "text"}]),
    ("image part extra keys", [{"type": "image", "cache_control": True, "id": "img_1", "detail": "high"}]),
    ("audio part extra keys", [{"type": "audio", "audio": {"data": "AAAA"}, "cache_control": True}]),
    ("video part extra keys", [{"type": "video", "video": {"url": "x"}, "fps": 2}]),
    ("empty array parts", []),
    ("string non-mapping item", ["plain string item"]),
    ("string and text part", ["plain", text_part("typed")]),
    ("number non-mapping item", [7, text_part("after number")]),
    ("boolean non-mapping item", [True, text_part("after bool")]),
    ("null non-mapping item", [None, text_part("after null")]),
    ("array non-mapping item", [["nested", "list"], text_part("after list")]),
    ("unicode media mix", [text_part("日本語 🙂"), img, text_part("مرحبا"), vid]),
]
for label, parts in vlm_part_variants:
    add("vlm_media", f"user content parts: {label}", [user(parts)])

# assistant-role media and media with channel tags
for label, parts in [
    ("assistant image then text", [img, text_part("answer text")]),
    ("assistant text then image", [text_part("answer text"), img]),
    ("assistant audio video", [aud, vid]),
    ("assistant image url shaped", [image_url_part, text_part("seen")]),
    ("assistant channel tagged text and image", [text_part("<|channel>thought\nhidden\n<channel|>visible"), img]),
    ("assistant image then channel tagged text", [img, text_part("  <|channel>t<channel|> shown  ")]),
    ("assistant missing type part", [{"text": "untagged"}]),
    ("assistant non-mapping string item", ["raw assistant item"]),
    ("assistant empty parts", []),
]:
    add("vlm_media", f"assistant content parts: {label}", [user("q"), asst(parts)])
    add("vlm_media", f"assistant content parts with tool history: {label}", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup"), asst(parts)])
    add("vlm_media", f"assistant content parts with tool call and reasoning: {label}", [
        user("q"), asst(parts, tool_calls=[call(id="c1")], reasoning="thinking"),
        toolmsg("ok", tool_call_id="c1", name="lookup")])

# media in tool content (string/array) and legacy tool_responses
for label, parts in [
    ("tool text image text", [text_part("see "), img, text_part("done")]),
    ("tool image only", [img]),
    ("tool image text", [img, text_part("caption")]),
    ("tool audio video", [aud, vid]),
    ("tool image_url shaped", [image_url_part, text_part("url result")]),
    ("tool missing type part", [{"text": "untagged tool"} , text_part("typed")]),
    ("tool non-mapping item", ["raw", text_part("typed")]),
    ("tool empty parts", []),
    ("tool whitespace text only", [text_part("   \n\t ")]),
    ("tool text missing text key", [{"type": "text"}, img]),
]:
    if label != "tool non-mapping item":
        add("vlm_media", f"tool content parts: {label}", [
            user("q"), asst("", tool_calls=[call(id="c1")]),
            toolmsg(parts, tool_call_id="c1", name="lookup")])
        add("vlm_media", f"tool content parts trailing user: {label}", [
            user("q"), asst("", tool_calls=[call(id="c1")]),
            toolmsg(parts, tool_call_id="c1", name="lookup"), user("next")])
    add("vlm_media", f"legacy tool_responses content: {label}", [
        user("q"), {"role": "assistant", "content": "", "tool_responses": [
            {"name": "lookup", "response": parts}]}])

# media in system / developer content (first message consumed by system block)
for role_label, role_fn in [("system", sys), ("developer", dev)]:
    for label, content in [
        ("string literal image tag", "sys <|image|> <|audio|> <|video|>"),
        ("parts image then text", [img, text_part("system text")]),
        ("parts text then image", [text_part("system text"), img]),
        ("parts all media", [img, aud, vid]),
        ("parts image_url shaped", [image_url_part, text_part("sys")]),
        ("parts image only", [img]),
        ("parts text only", [text_part("sys part")]),
        ("parts two text parts", [text_part("first "), text_part("second")]),
        ("parts text with whitespace", [text_part("  a  "), text_part("\n b \n")]),
        ("parts empty", []),
        ("parts text missing text key", [{"type": "text"}]),
        ("parts missing type", [{"text": "untagged"}]),
        ("parts non-mapping item", ["raw system item"]),
        ("parts unknown type", [{"type": "file", "file": "x"}, text_part("after")]),
        ("parts unicode text and image", [text_part("システム 🙂"), img, text_part("東京")]),
        ("parts with extra keys", [{"type": "image", "cache_control": True}, text_part("x")]),
    ]:
        add("vlm_media", f"{role_label} content media: {label}", [
            role_fn(content), user("Question")])
        add("vlm_media", f"{role_label} content media with tools: {label}", [
            role_fn(content), user("Question")],
            tools=[tool("t", "d", obj({"a": {"type": "string"}}))])
add("vlm_media", "later system message with media parts", [
    sys("initial"), user("q"), sys([img, text_part("later system")]), user("q2")])
add("vlm_media", "later developer message with media parts", [
    sys("initial"), user("q"), dev([text_part("later dev"), aud]), user("q2")])
add("vlm_media", "multi-role media conversation", [
    sys([text_part("sys"), img]), user([text_part("u1"), img, image_url_part]),
    asst([text_part("a1"), vid]), toolmsg([text_part("t1"), aud], tool_call_id="c1", name="f"),
    user([video_url_part, text_part("u2")])])

# media conversations under thinking / generation switches
for et in [True, False]:
    for label, msgs in [
        ("user image", [user([text_part("look"), img])]),
        ("system media", [sys([text_part("s"), img]), user("x")]),
        ("assistant media", [user("q"), asst([img, text_part("a")])]),
        ("tool media", [user("q"), asst("", tool_calls=[call(id="c1")]),
                        toolmsg([text_part("r"), vid], tool_call_id="c1", name="lookup")]),
    ]:
        add("vlm_media", f"enable_thinking {et} media {label}", msgs,
            ctx={"enable_thinking": et})
for agp in [True, False]:
    add("vlm_media", f"add_generation_prompt {agp} user media",
        [user([img, text_part("describe")])], ctx={"add_generation_prompt": agp})

# ---------------------------------------------------------------------------
# 10. template_edges: qat vs non-qat template semantic seams
# ---------------------------------------------------------------------------
# A. system content as content-parts array (qat loops parts with trailing space;
#    non-qat applies trim directly to the sequence)
for label, content in [
    ("single text part", [text_part("You are helpful.")]),
    ("two text parts", [text_part("One."), text_part("Two.")]),
    ("three text parts mixed whitespace", [text_part("  A  "), text_part(" "), text_part("\nB\n")]),
    ("empty array", []),
    ("text part missing text", [{"type": "text"}]),
    ("image part only", [img]),
    ("image and text", [img, text_part("caption")]),
    ("unknown part type", [{"type": "file"}, text_part("after")]),
    ("missing type part", [{"text": "untagged"}]),
    ("non-mapping string item", ["raw"]),
    ("text part with channel tags", [text_part("<|channel>t<channel|>visible")]),
    ("unicode parts", [text_part("日本語"), text_part("🙂 emoji")]),
]:
    add("template_edges", f"system parts array {label}", [sys(content), user("Hi")])
    add("template_edges", f"developer parts array {label}", [dev(content), user("Hi")])
    add("template_edges", f"system parts array tools enable_thinking {label}", [sys(content), user("Hi")],
        tools=[tool("t", "d", obj({"a": {"type": "string"}}))], ctx={"enable_thinking": True})
for label, content in [
    ("mapping", {"type": "text", "text": "mapped system"}),
    ("numeric 0", 0),
    ("numeric 1", 1),
    ("boolean true", True),
    ("boolean false", False),
    ("null", None),
    ("nested array", [["inner"]]),
    ("number sequence", [1, 2, 3]),
]:
    add("template_edges", f"system non-string non-parts content {label}", [
        sys(content), user("Hi")])
add("template_edges", "system parts after tools declaration", [
    sys("first"), user("q"), sys([text_part("later system array")]), user("again")],
    tools=[tool("t", "d", obj({"a": {"type": "string"}}))])

# B. tool response closing-turn newline (qat has_content vs non-qat
#    not message.get('content'))
tool_close_contents = [
    ("space string", " "),
    ("newline tab string", "\n\t "),
    ("empty string", ""),
    ("normal string", "result"),
    ("null content", None),
    ("missing content", ...),
    ("empty array", []),
    ("array whitespace text", [text_part("   ")]),
    ("array empty text", [text_part("")]),
    ("array normal text", [text_part("ok")]),
    ("array two texts second whitespace", [text_part("ok"), text_part("  ")]),
    ("array image only", [img]),
    ("array image plus whitespace text", [img, text_part(" ")]),
    ("array image plus normal text", [img, text_part("ok")]),
    ("array text missing text key", [{"type": "text"}]),
    ("array unknown type only", [{"type": "file"}]),
    ("array mapping item", [{"type": "text", "text": "x"}]),
    ("mapping non-empty", {"value": "x"}),
    ("empty mapping", {}),
    ("number 0", 0),
    ("number 1", 1),
    ("boolean false", False),
    ("boolean true", True),
]
for label, content in tool_close_contents:
    tool_message = {"role": "tool", "tool_call_id": "c1", "name": "lookup"}
    if content is not ...:
        tool_message["content"] = content
    add("template_edges", f"tool result closing newline {label}", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        tool_message, user("follow up")])
    add("template_edges", f"tool result closing newline {label} last message", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        tool_message])
    add("template_edges", f"tool result closing newline {label} generation false", [
        user("q"), asst("", tool_calls=[call(id="c1")]),
        tool_message], ctx={"add_generation_prompt": False})

# legacy tool_responses on assistant message with content edge values
for label, content in [
    ("whitespace", "   "),
    ("empty string", ""),
    ("missing", ...),
    ("null", None),
    ("number 1", 1),
    ("number 0", 0),
    ("array whitespace", [text_part(" ")]),
    ("image only array", [img]),
    ("normal text", "calling"),
]:
    assistant = {"role": "assistant", "tool_responses": [
        {"name": "lookup", "response": "ok"}]}
    if content is not ...:
        assistant["content"] = content
    add("template_edges", f"legacy tool_responses closing newline {label}", [
        user("q"), assistant, user("follow up")])
    add("template_edges", f"legacy tool_responses closing newline {label} last", [
        user("q"), assistant])

# C. tool schema properties named like standard keys
standard_prop_names = ["type", "description", "properties", "required", "nullable"]
for key in standard_prop_names:
    add("template_edges", f"top-level property named standard key {key}", [user("q")],
        tools=[tool("t", "d", obj({key: {"type": "string", "description": f"prop {key}"}}))])
    add("template_edges", f"top-level standard key property with required {key}", [user("q")],
        tools=[tool("t", "d", obj({key: {"type": "integer"}, "normal": {"type": "string"}}, [key, "normal"]))])
add("template_edges", "all standard-named top-level properties", [user("q")],
    tools=[tool("t", "d", obj({
        "type": {"type": "string"},
        "description": {"type": "string"},
        "properties": {"type": "string"},
        "required": {"type": "string"},
        "nullable": {"type": "string"},
        "normal": {"type": "number"},
    }, ["type", "normal"]))])
add("template_edges", "standard-named properties with enum and nullable", [user("q")],
    tools=[tool("t", "d", obj({
        "type": {"type": "string", "enum": ["a", "b"]},
        "description": {"type": "string", "nullable": True},
        "properties": {"type": "array", "items": {"type": "string"}},
        "required": {"type": "object", "properties": {"x": {"type": "string"}}},
        "nullable": {"type": "boolean"},
    }))])
add("template_edges", "nested object properties named standard keys", [user("q")],
    tools=[tool("t", "d", obj({
        "outer": obj({
            "type": {"type": "string"},
            "description": {"type": "string"},
            "properties": {"type": "string"},
            "required": {"type": "string"},
            "nullable": {"type": "string"},
            "inner_normal": {"type": "string"},
        }, ["inner_normal"]),
    }))])
add("template_edges", "nested object fallback mapping standard keys filtered", [user("q")],
    tools=[tool("t", "d", {"type": "object", "properties": {
        "outer": {"type": "object", "description": "no properties mapping",
                  "x": {"type": "string"}}}})])
add("template_edges", "three-level nested standard-named keys", [user("q")],
    tools=[tool("t", "d", obj({
        "l1": obj({
            "type": {"type": "string"},
            "l2": obj({
                "required": {"type": "string"},
                "l3": {"type": "object", "properties": {
                    "description": {"type": "string"},
                    "properties": {"type": "string"},
                    "leaf": {"type": "string"},
                }},
            }),
        }),
    }))])
add("template_edges", "array items properties standard keys", [user("q")],
    tools=[tool("t", "d", obj({
        "rows": {"type": "array", "items": obj({
            "type": {"type": "string"},
            "description": {"type": "string"},
            "required": {"type": "string"},
            "normal": {"type": "string"},
        }, ["normal"])},
    }))])
add("template_edges", "case sensitive standard key names not filtered", [user("q")],
    tools=[tool("t", "d", obj({
        "Type": {"type": "string"},
        "DESCRIPTION": {"type": "string"},
        "Properties": {"type": "string"},
        "Required": {"type": "string"},
        "Nullable": {"type": "string"},
        "type": {"type": "string"},
    }))])
add("template_edges", "standard-named props inside nested array items in nested object", [user("q")],
    tools=[tool("t", "d", obj({
        "outer": obj({
            "list": {"type": "array", "items": obj({"type": {"type": "string"}})}
        })
    }))])
add("template_edges", "standard-named property with unicode siblings", [user("q")],
    tools=[tool("t", "d", obj({
        "type": {"type": "string"},
        "説明": {"type": "string", "description": "日本語"},
        "required": {"type": "string", "description": "🙂"},
    }))])

# D. NSNumber dynamic types, additionalContext numbers, deep nesting, unicode
def nested_schema(depth):
    schema = {"type": "string", "description": "leaf"}
    for i in range(depth):
        schema = obj({f"child_{i}": schema})
    return obj({"root": schema})

for depth in [62, 63]:
    add("template_edges", f"tool schema nested object depth {depth}", [user("q")],
        tools=[tool("deep", "Deep schema.", nested_schema(depth))])

def nested_args(depth):
    value = {"leaf": "x"}
    for i in range(depth):
        value = {f"k{i}": value}
    return value

for depth in [62, 63, 64]:
    add("template_edges", f"tool call arguments nested depth {depth}", [
        user("q"), asst("", tool_calls=[call(arguments=nested_args(depth), id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup")])

def nested_list(depth):
    value = ["x"]
    for _ in range(depth):
        value = [value]
    return value

for depth in [60]:
    add("template_edges", f"tool schema enum nested list depth {depth}", [user("q")],
        tools=[tool("t", "d", obj({"e": {"type": "string", "enum": nested_list(depth)}}))])

for depth in [60, 63]:
    add("template_edges", f"tool call argument nested array depth {depth}", [
        user("q"), asst("", tool_calls=[call(arguments={"a": nested_list(depth)}, id="c1")]),
        toolmsg("ok", tool_call_id="c1", name="lookup")])

add("template_edges", "tool call arguments NSNumber 0 and 1", [
    user("q"), asst("", tool_calls=[call(arguments={"zero": 0, "one": 1, "neg": -1, "f1": 1.0, "f0": 0.0}, id="c1")]),
    toolmsg("ok", tool_call_id="c1", name="lookup")])
add("template_edges", "tool call arguments nested NSNumber mixed with bool", [
    user("q"), asst("", tool_calls=[call(arguments={
        "a": [0, 1, True, False, 1.0, 0.0, 0.5, None, {"n": 1}]}, id="c1")]),
    toolmsg("ok", tool_call_id="c1", name="lookup")])
add("template_edges", "tool response mapping NSNumber values", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg({"ok": 1, "err": 0, "ratio": 1.0, "half": 0.5, "flag": True, "none": None},
            tool_call_id="c1", name="lookup")])
add("template_edges", "tool response NSNumber content 1", [
    user("q"), asst("", tool_calls=[call(id="c1")]),
    toolmsg(1, tool_call_id="c1", name="lookup"), user("next")])
add("template_edges", "tool schema enum numeric NSNumber values", [user("q")],
    tools=[tool("t", "d", obj({"e": {"type": "string", "enum": [0, 1, 1.0, 0.5, -2]}}))])
add("template_edges", "tool schema required numeric NSNumber items", [user("q")],
    tools=[tool("t", "d", {"type": "object", "properties": {"a": {"type": "string"}}, "required": [1, 0, "a"]})])
add("template_edges", "tool schema default-like extra keys NSNumber", [user("q")],
    tools=[tool("t", "d", obj({"a": {"type": "string", "minimum": 0, "maximum": 1, "default": 1.0}}))])
add("template_edges", "tool call numeric id matches numeric tool_call_id", [
    user("q"), asst("", tool_calls=[{"id": 1, "function": {"name": "fn", "arguments": {"a": 1}}}]),
    {"role": "tool", "tool_call_id": 1, "name": "fn", "content": "r1"}])
add("template_edges", "tool call string id vs numeric tool_call_id mismatch", [
    user("q"), asst("", tool_calls=[{"id": "1", "function": {"name": "fn", "arguments": {"a": 0}}}]),
    {"role": "tool", "tool_call_id": 1, "name": "fn", "content": "r1"}])
for label, ctx in [
    ("enable_thinking 1", {"enable_thinking": 1}),
    ("enable_thinking 0", {"enable_thinking": 0}),
    ("enable_thinking 1.0", {"enable_thinking": 1.0}),
    ("add_generation_prompt 1", {"add_generation_prompt": 1}),
    ("add_generation_prompt 0", {"add_generation_prompt": 0}),
    ("enable_thinking empty string", {"enable_thinking": ""}),
]:
    add("template_edges", f"additionalContext truthiness {label}", [user("hi")], ctx=ctx)
add("template_edges", "tool property value null", [user("q")],
    tools=[tool("t", "d", obj({"a": None}))])
add("template_edges", "tool entry non-mapping string", [user("q")], tools=["bad tool"])
add("template_edges", "message role numeric", [{"role": 1, "content": "x"}, user("y")])
add("template_edges", "assistant content array non-mapping and missing type", [
    user("q"), asst(["raw", {"text": "untagged"}, text_part("typed")])])
add("template_edges", "unicode standard keys nested tool schema", [user("q")],
    tools=[tool("説明", "説明 🙂", obj({
        "type": {"type": "string", "description": "値"},
        "ключ": {"type": "object", "properties": {
            "required": {"type": "string", "description": "必須"},
            "é": {"type": "string", "enum": ["café", "naïve"]},
        }},
    }, ["type"]))])


# ---------------------------------------------------------------------------
# write
# ---------------------------------------------------------------------------
if len(_sys.argv) < 2:
    print("usage: generate_gemma4_parity_corpus_v2.py <out.json>", file=_sys.stderr)
    _sys.exit(2)

counts = Counter(c["category"] for c in cases)
ids = [c["id"] for c in cases]
descs = [c["description"] for c in cases]
assert len(ids) == len(set(ids)), "duplicate ids"
assert len(descs) == len(set(descs)), "duplicate descriptions"
assert len(cases) == 1164, f"expected 1,164 cases, got {len(cases)}"
assert dict(sorted(counts.items())) == {
    "bos": 16, "content_parts": 43, "core": 82, "fuzz": 70,
    "template_edges": 179, "thinking": 113, "tool_calls": 110,
    "tool_results": 61, "tools": 89, "unicode_long": 231, "vlm_media": 170,
}, f"unexpected category counts: {dict(sorted(counts.items()))}"
corpus = {
    "schema": "darkbloom-gemma4-native-chat-parity-v1",
    "template_sha256": "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413",
    "default_bos_token": "<bos>",
    "case_count": len(cases),
    "categories": dict(sorted(counts.items())),
    "cases": cases,
}
with open(_sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(corpus, f, ensure_ascii=False, separators=(",", ":"))
print(f"{len(cases)} cases, {dict(sorted(counts.items()))}")
