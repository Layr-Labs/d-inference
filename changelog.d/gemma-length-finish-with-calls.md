### Gemma 4 tool responses cut at the token limit can finish as `length`

With `DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS=1`, a Gemma 4 `auto` request
with declared tools whose response the token limit ended finishes `length` even
when it holds calls that were complete before the limit, as an Inkling 2 one
already does. Without it, such a response finishes `tool_calls`, as before, so
a client may act on a list the limit cut short. The calls still leave, each
checked, and a response the limit did not end is unchanged. The switch is
Gemma 4's own: Inkling 2 keeps its default either way, and
`DARKBLOOM_LENGTH_FINISH_WITH_CALLS` still sets every model at once.
