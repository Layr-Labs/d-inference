# Tool-call argument widening fixture

`qual_widening.json` comes from a model-served tool-call fuzz: 166 synthetic
OpenRouter-style requests (generated tool declarations with `oneOf`/`anyOf`,
`const`, patterns, bounds, non-ASCII and dotted keys, nested arrays), each
served by this provider with the argument grammar off and on, and by a
reference server.

- `tools`: the distinct function declarations involved.
- `cases`: one parameter of one tool, whose declared schema is an object or
  an array (also through `anyOf`/`oneOf`).
  - `admit`: values served calls wrote that the declared schema admits under
    Draft 7, also with every object closed to its declared keys (as the grammar
    generates objects). At most four per parameter.
  - `refuse`: the six values the argument-grammar arm wrote that break a node
    the widened grammar holds (`source`: the request id).

Every text is the parameter's text in the call frame: JSON as Python's
`json.dumps(value, ensure_ascii=False)` writes it. `ToolArgumentWideningTests`
reads it. No model output beyond these argument values is included.
