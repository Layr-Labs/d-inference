### Gemma 4 tool calls refused by their check can be retried on the same Mac (opt-in)

- With `DARKBLOOM_GEMMA_AUTO_CALL_RETRY=1` (or `on`, `true`, `yes`), a Gemma 4 `tool_choice` `auto` call that breaks the tool's declared schema, and is refused before any of the response left, is served once more on the same Mac: the same prompt, as a `required` call that Gemma's tool grammar holds to a declared function and its schema. The request then ends with a valid call instead of a refusal the coordinator must retry elsewhere. The response and its usage are the retry's alone.
- Off by default; `0` keeps it off, as in 0.10.20.
