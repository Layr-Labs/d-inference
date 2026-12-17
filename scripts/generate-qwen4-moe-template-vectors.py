#!/usr/bin/env python3
"""Write provider-swift/Tests/ProviderCoreTests/Fixtures/Qwen4MoE/template_parity_vectors.json.

Qwen4-35B-A3B (`qwen4_moe`) is trained on Qwen's own chat encoder
(`encoding_qwen4.py`, Qwen/Qwen4-35B-A3B). The provider renders the
`tokenizer-compat/chat_template.jinja` that Qwen ships beside it, as served
(the loop variable `call` renamed, which swift-jinja reserves). Each case here
is a request the provider renders and the string the reference encoder renders
for it, with the template context the provider passes (effort and thinking
switch, `ReasoningEffort.qwen4MoELevel`).

Tool declarations and JSON tool arguments render as the encoder writes them
(`json.dumps(..., ensure_ascii=False)`, members in the order the request sent
them): the provider always renders this family with Transformers' filters and
the caller's JSON order (`HFTemplateFilters.transformersOnlyModelTypes`,
`TemplateJSONOrder.callerArgumentModelTypes`).

`Qwen4MoETemplateParityTests` renders every case through the production prompt
pipeline and swift-jinja and compares. With `--template`, this script also
renders the compat template with Jinja2 as Transformers does and requires the
same strings, so the fixture records agreement of the template and the encoder,
not only of Swift and this script.

With `--golden`, the listed cases of an encoder golden file
(`{"cases": [{"id", "messages", "tools", "options", "expected": {"text"}}]}`,
tool-call arguments as objects in insertion order) join as requests: their
arguments are sent as JSON strings, and the encoder's string must equal the
file's.

Usage:
  scripts/generate-qwen4-moe-template-vectors.py --encoding ENCODING_QWEN4_PY \\
      [--template CHAT_TEMPLATE_JINJA] [--golden GOLDEN_JSON] [OUTPUT]

ENCODING_QWEN4_PY is encoding_qwen4.py from Qwen/Qwen4-35B-A3B at
c06f0c19d9411aba77f8d5948f69ae825c7161cb (SHA-256 65b904c1...). It needs no
tokenizer (strings only). Jinja2 is needed only for --template.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import importlib.util
import json
import sys
from pathlib import Path

ENCODING_SHA256 = "65b904c1196040fce39387469b9c94a80d005a031eef441fdcdc282f2ee50ad7"
MODEL = "qwen4-35b-a3b"

WEATHER_TOOL = {
    "type": "function",
    "function": {
        "name": "get_weather",
        "description": "Get the current weather for a city.",
        "parameters": {
            "type": "object",
            "properties": {
                "city": {"type": "string", "description": "City name"},
                "days": {"type": "integer", "description": "Forecast days"},
            },
            "required": ["city"],
        },
    },
}

# Members out of sorted order, so the two JSON renderings differ in order too.
SEARCH_TOOL = {
    "type": "function",
    "function": {
        "name": "search_docs",
        "parameters": {
            "type": "object",
            "properties": {
                "query": {"type": "string"},
                "filters": {
                    "type": "object",
                    "properties": {"lang": {"type": "string"}, "after": {"type": "string"}},
                },
            },
            "required": ["query"],
        },
        "description": "Search the docs.",
    },
}


def user(text: str) -> dict:
    return {"role": "user", "content": text}


def case(name: str, messages: list[dict], encoder: dict, context: dict, **request) -> dict:
    body = {"model": MODEL, "messages": messages}
    body.update(request)
    return {"name": name, "body": body, "encoder": encoder, "context": context}


CASES = [
    case("default_effort", [{"role": "system", "content": "You are terse."}, user("Hello")],
         encoder={}, context={"enable_thinking": None, "reasoning_effort": None}),
    case("effort_medium_renders_high", [user("Plan a trip.")], encoder={"reasoning_effort": "high"},
         context={"enable_thinking": None, "reasoning_effort": "high"}, reasoning_effort="medium"),
    case("effort_max_renders_xhigh", [user("Prove it.")], encoder={"reasoning_effort": "xhigh"},
         context={"enable_thinking": None, "reasoning_effort": "xhigh"}, reasoning={"effort": "max"}),
    case("effort_minimal_renders_low", [user("Quick one.")], encoder={"reasoning_effort": "low"},
         context={"enable_thinking": None, "reasoning_effort": "low"}, reasoning_effort="minimal"),
    case("effort_none_renders_off", [user("No thinking.")],
         encoder={"enable_thinking": False, "reasoning_effort": "off"},
         context={"enable_thinking": False, "reasoning_effort": "off"}, reasoning_effort="none"),
    case("thinking_switch_off", [user("No thinking.")], encoder={"enable_thinking": False},
         context={"enable_thinking": False, "reasoning_effort": None},
         chat_template_kwargs={"enable_thinking": False}),
    case("thinking_switch_off_wins_over_effort", [user("No thinking.")],
         encoder={"enable_thinking": False, "reasoning_effort": "off"},
         context={"enable_thinking": False, "reasoning_effort": "off"},
         enable_thinking=False, reasoning_effort="high"),
    case("thinking_on_effort_none_renders_low", [user("Think a little.")],
         encoder={"enable_thinking": True, "reasoning_effort": "low"},
         context={"enable_thinking": True, "reasoning_effort": "low"},
         reasoning={"enabled": True, "effort": "none"}),
    case("assistant_history_trims_reasoning_and_content", [
        {"role": "system", "content": "Be helpful."},
        user("What is 2+2?"),
        {"role": "assistant", "content": "  4  \n", "reasoning_content": "\n  Add them.  \n"},
        user("And 3+3?"),
    ], encoder={}, context={"enable_thinking": None, "reasoning_effort": None}),
    case("assistant_history_thinking_off_empty_think", [
        user("Hi"), {"role": "assistant", "content": "Hello!"}, user("Bye"),
    ], encoder={"enable_thinking": False, "reasoning_effort": "off"},
        context={"enable_thinking": False, "reasoning_effort": "off"}, reasoning_effort="none"),
    case("tool_flow_string_arguments", [
        user("Weather in Paris?"),
        {"role": "assistant", "content": "", "tool_calls": [
            {"id": "call_1", "type": "function",
             "function": {"name": "get_weather", "arguments": "{\"city\": \"Paris\", \"days\": 2}"}}]},
        {"role": "tool", "tool_call_id": "call_1", "content": "{\"temp\": 21}"},
    ], encoder={}, context={"enable_thinking": None, "reasoning_effort": None},
        tools=[WEATHER_TOOL]),
    case("parallel_tool_results_reordered", [
        {"role": "system", "content": "Use tools."},
        user("Paris and Rome?"),
        {"role": "assistant", "content": "Checking both.", "reasoning_content": "Two calls.", "tool_calls": [
            {"id": "a", "type": "function", "function": {"name": "get_weather", "arguments": "{\"city\": \"Paris\"}"}},
            {"id": "b", "type": "function", "function": {"name": "get_weather", "arguments": "{\"city\": \"Rome\"}"}},
        ]},
        {"role": "tool", "tool_call_id": "b", "content": "Rome: 25"},
        {"role": "tool", "tool_call_id": "a", "content": "Paris: 21"},
    ], encoder={"reasoning_effort": "xhigh"}, context={"enable_thinking": None, "reasoning_effort": "xhigh"},
        tools=[WEATHER_TOOL, SEARCH_TOOL], reasoning_effort="xhigh"),
    case("object_arguments_and_unsorted_schema", [
        user("Find docs."),
        {"role": "assistant", "content": None, "tool_calls": [
            {"id": "s1", "type": "function", "function": {"name": "search_docs",
             "arguments": "{\"query\": \"paging\", \"filters\": {\"lang\": \"en\", \"after\": \"2026\"}}"}}]},
        {"role": "tool", "tool_call_id": "s1", "content": "3 results"},
        user("Summarize them."),
    ], encoder={}, context={"enable_thinking": None, "reasoning_effort": None},
        tools=[SEARCH_TOOL]),
]

# Messages as the provider's media path hands them to the template
# (`Qwen3VLMessageGenerator`): placeholders only, decoded media stay outside.
TEMPLATE_CASES = [
    {"name": "image_then_text", "messages": [
        {"role": "user", "content": [{"type": "image"}, {"type": "text", "text": "Describe this image."}]}],
     "context": {}},
    {"name": "video_thinking_off", "messages": [
        {"role": "user", "content": [{"type": "text", "text": "What happens?"}, {"type": "video"}]}],
     "context": {"enable_thinking": False}},
]


GOLDEN_IDS = ["tools-two-system", "effort-low-tools", "effort-off-tools", "enable-thinking-false",
              "toolcall-2-results-outoforder"]


def golden_cases(path: Path) -> list[dict]:
    """The listed golden cases as requests: arguments as JSON strings, the
    options as the request's own controls, the context the provider passes."""
    cases = {each["id"]: each for each in json.loads(path.read_text(encoding="utf-8"))["cases"]}
    out = []
    for golden_id in GOLDEN_IDS:
        golden = cases[golden_id]
        messages = copy.deepcopy(golden["messages"])
        for message in messages:
            for call in message.get("tool_calls") or []:
                call["function"]["arguments"] = json.dumps(call["function"]["arguments"], ensure_ascii=False)
        options = golden["options"]
        request, encoder, context = {}, {}, {"enable_thinking": None, "reasoning_effort": None}
        if golden.get("tools"):
            request["tools"] = golden["tools"]
        if "reasoning_effort" in options:
            request["reasoning_effort"] = options["reasoning_effort"]
            off = options["reasoning_effort"] == "off"
            encoder = {"enable_thinking": False, "reasoning_effort": "off"} if off else {
                "reasoning_effort": options["reasoning_effort"]}
            context = {"enable_thinking": False if off else None, "reasoning_effort": encoder["reasoning_effort"]}
        if "enable_thinking" in options:
            request["enable_thinking"] = options["enable_thinking"]
            encoder["enable_thinking"] = options["enable_thinking"]
            context["enable_thinking"] = options["enable_thinking"]
        spec = case(f"golden/{golden_id}", messages, encoder, context, **request)
        spec["golden_text"] = golden["expected"]["text"]
        out.append(spec)
    return out


def load_encoder(path: Path):
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if digest != ENCODING_SHA256:
        raise SystemExit(f"{path}: SHA-256 {digest}, expected the pinned {ENCODING_SHA256}")
    spec = importlib.util.spec_from_file_location("encoding_qwen4", path)
    module = importlib.util.module_from_spec(spec)
    sys.modules["encoding_qwen4"] = module
    spec.loader.exec_module(module)
    return module.Qwen4ChatEncoder(tokenizer=None)


def encoder_text(encoder, messages, tools, kwargs) -> str:
    return encoder.render_string(messages, tools, add_generation_prompt=True, **kwargs)


def template_messages(messages: list[dict]) -> list[dict]:
    """What the provider hands the template: arguments decoded to objects."""
    out = copy.deepcopy(messages)
    for message in out:
        for call in message.get("tool_calls") or []:
            call["function"]["arguments"] = json.loads(call["function"]["arguments"] or "{}")
        if message.get("content") is None:
            message["content"] = ""
    return out


def jinja_render(template_path: Path, messages, tools, context: dict) -> str:
    import jinja2
    from jinja2 import nodes
    from jinja2.ext import Extension
    from jinja2.sandbox import ImmutableSandboxedEnvironment

    class Generation(Extension):
        tags = {"generation"}

        def parse(self, parser):
            lineno = next(parser.stream).lineno
            body = parser.parse_statements(("name:endgeneration",), drop_needle=True)
            return nodes.Scope(body).set_lineno(lineno)

    def raise_exception(message):
        raise jinja2.exceptions.TemplateError(message)

    def tojson(value, ensure_ascii=False, indent=None, separators=None, sort_keys=False):
        return json.dumps(value, ensure_ascii=ensure_ascii, indent=indent, separators=separators,
                          sort_keys=sort_keys)

    environment = ImmutableSandboxedEnvironment(trim_blocks=True, lstrip_blocks=True, extensions=[Generation])
    environment.filters["tojson"] = tojson
    environment.globals["raise_exception"] = raise_exception
    source = template_path.read_bytes().decode("utf-8")
    variables = {"messages": messages, "add_generation_prompt": True}
    if tools:
        variables["tools"] = tools
    variables.update({key: value for key, value in context.items() if value is not None})
    return environment.from_string(source).render(**variables)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--encoding", type=Path, required=True)
    parser.add_argument("--template", type=Path)
    parser.add_argument("--golden", type=Path)
    default = (Path(__file__).resolve().parent.parent
               / "provider-swift/Tests/ProviderCoreTests/Fixtures/Qwen4MoE/template_parity_vectors.json")
    parser.add_argument("output", type=Path, nargs="?", default=default)
    args = parser.parse_args()
    encoder = load_encoder(args.encoding)

    vectors = []
    for spec in CASES + (golden_cases(args.golden) if args.golden else []):
        body, name = spec["body"], spec["name"]
        expected = encoder_text(encoder, body["messages"], body.get("tools"), spec["encoder"])
        if "golden_text" in spec and spec["golden_text"] != expected:
            raise SystemExit(f"{name}: the encoder no longer renders the golden text")
        if args.template:
            rendered = jinja_render(args.template, template_messages(body["messages"]), body.get("tools"),
                                    spec["context"])
            if rendered != expected:
                raise SystemExit(f"{name}: the compat template and the encoder disagree\n"
                                 f"template: {rendered!r}\nencoder:  {expected!r}")
        # The request bytes as sent: member order is part of the contract.
        vectors.append({"name": name, "body_json": json.dumps(body, ensure_ascii=False),
                        "context": spec["context"], "expected": expected})

    template_vectors = []
    for spec in TEMPLATE_CASES:
        kwargs = {key: value for key, value in spec["context"].items() if value is not None}
        expected = encoder.render_string(spec["messages"], None, add_generation_prompt=True, **kwargs)
        if args.template:
            rendered = jinja_render(args.template, spec["messages"], None, spec["context"])
            if rendered != expected:
                raise SystemExit(f"{spec['name']}: the compat template and the encoder disagree")
        template_vectors.append({"name": spec["name"], "messages": spec["messages"],
                                 "context": spec["context"], "expected": expected})

    document = {
        "schema": "darkbloom-qwen4-moe-template-parity-v1",
        "encoder": {"repository": "Qwen/Qwen4-35B-A3B",
                    "revision": "c06f0c19d9411aba77f8d5948f69ae825c7161cb",
                    "file": "encoding_qwen4.py", "sha256": ENCODING_SHA256},
        "cases": vectors,
        "template_cases": template_vectors,
    }
    args.output.write_text(json.dumps(document, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"{args.output}: {len(vectors)} request cases, {len(template_vectors)} template cases")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
