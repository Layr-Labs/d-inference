### Local API: a refused answer says the model's output broke the request

- When the local API refuses a non-streamed answer because the model's output broke the request (a `response_format` answer that is not the requested JSON, or a second tool call with `parallel_tool_calls: false`), the 422 now carries code `tool_noncompliance` and a message naming what was broken. Before, it said "Internal inference failure.", which read as a server fault. The message never quotes the request or the output.
- `DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE=0` restores the earlier message. The LaunchAgent forwards it.
