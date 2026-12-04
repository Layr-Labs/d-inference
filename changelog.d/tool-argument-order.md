### Tool-call arguments in generation order

- Qwen XML tool calls (Qwen 3.5–3.8, Qwen4, Nemotron) now return their arguments in the order the model wrote them, streamed and complete, instead of sorted by key. A call `NativeToolStreamRouter` publishes whole (a buffered `strict` Qwen 3.6 call, a forced call) writes the call's own JSON (`encodedArguments(using: .openAIServer)`), so streamed fragments, the non-stream Chat body and Responses `function_call.arguments` are the same string. Nested objects stay key-sorted.
- `DARKBLOOM_TOOL_ARGUMENT_ORDER=0` returns them key-sorted, as before; the LaunchAgent forwards it to the installed service.
- A parameter repeated within one Qwen XML call keeps its first value and the repeat is dropped, streamed and complete, so the arguments never hold a duplicate key (`DARKBLOOM_TOOL_PARSER_FIXES=0` restores the earlier handling and the SDK's other parser fixes; the LaunchAgent forwards it).
