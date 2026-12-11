### One same-Mac retry on the function a refused Gemma 4 call chose

With `DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY=1`, a Gemma 4 `auto` tool call to a
declared function that is refused before any of the response left, for a
schema miss other than `format` or `pattern` alone (an undeclared key, a value
of another type, a missing required key), is served once more on the same Mac
when the request's declared tools as a whole have no compiled form. The prompt
renders exactly as before; only the sampler's grammar is built from that
function's schema, so the call can name only it and write only arguments its
schema takes. Where the grammar cannot hold that schema as written, it holds
the widened schema, and the call is checked against the schema as sent before
it leaves. The whole response is generated again and checked again; a second
refusal ends the response, and a retry is never retried. Nothing of the refused
attempt leaves, and the caller is billed for the retry alone. Off by default.
