### Gemma 4 tool calls are checked for formats and patterns

Gemma 4 tool calls are now also checked for string formats (dates, email
addresses and similar) and text patterns, as OpenRouter checks them, wherever a
call is already checked: a `strict` function, a forced call outside the
compiled subset, a call cut at the limit, or an `auto` call before any of the
response has left. A call that breaks them is refused and tried on another Mac,
and ends in an error if it still breaks them. Before, such a call left this Mac
and counted against the endpoint as a schema mismatch.
`DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS=0` turns this off; the LaunchAgent
forwards it.
