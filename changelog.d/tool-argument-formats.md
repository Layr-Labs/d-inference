### Tool-call checks can assert argument formats (opt-in)

- With `DARKBLOOM_TOOL_ARGUMENT_FORMATS=1` (or `on`, `true`, `yes`), the tool-call check also asserts a string argument's JSON Schema `format` (`date-time`, `date`, `time`, `email`, `uuid`, `ipv4`, `uri`) the way OpenRouter's tool-call validator does. A Gemma 4 `auto` call whose argument breaks its format is then refused while nothing of the response has left, so Darkbloom can retry the request on another Mac, instead of being returned and counted by OpenRouter as a tool-call error. Other formats, and very long values, are not checked.
- Off by default; off, `format` is never checked, as in 0.10.20.
