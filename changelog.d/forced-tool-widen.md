### Forced tool choice outside the compiled schema subset

- A `required` or named `tool_choice` whose parameters fall outside the compiled forced-choice subset (`anyOf`/`oneOf`/`allOf`, `pattern`, `format`, string lengths, numeric bounds, number enums, arrays of more than 16 items, non-ASCII or dotted property names, schema-valued `additionalProperties`) is served on Qwen 3.5–3.8, Qwen4 and Nemotron instead of refused with HTTP 400. The call is still forced (presence, name, cardinality); its arguments are held to the caller's schema when the function is `strict` or the call was cut off, and otherwise leave as generated, as an `auto` call without `strict` does.
- `DARKBLOOM_FORCED_TOOL_WIDEN=0` restores the refusal; the LaunchAgent forwards it.
