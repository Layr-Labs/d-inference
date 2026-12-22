### Qwen4 tool calls stream while they are generated

- Qwen4-35B-A3B `tool_choice` `auto` calls now reach a streaming client as they are written, instead of whole at the end of the answer. This applies to tools whose schema the call grammar fully enforces: plain objects, strings, string enums, booleans, numbers, integers and arrays of these. Calls to any other tool still arrive whole, after today's check.
- The end of a streamed call is sent only after the whole call passes its schema check. A call that is cancelled, cut by the token limit or stopped by a failure is never closed.
- A held call that fails its schema check is still left out once anything of the response has been sent, and the response finishes with the other calls. A streamed call now counts as sent, as text and reasoning already did, including the line break Qwen4 writes between calls. Only a response of which nothing has been sent is refused and served again. The local schema counts show the call as `dropped`.
- Requests with stop strings, or an output limit under 4,096 tokens, keep whole calls. `DARKBLOOM_QWEN4_STREAM_TOOL_CALLS=0` restores whole calls for every request.
- `/metrics` counts calls streamed, calls held and why, and calls that ended early, without any call content.
