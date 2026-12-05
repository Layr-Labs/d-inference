### Held Qwen tool calls cap the whitespace the parser skips

- When the grammar holds a Qwen tool call, each run of whitespace the call parser ignores is capped at 64 bytes. These are the runs between the JSON tokens of an argument, after a complete argument, and before a forced call opens. Before, a model that wanted to write something the declaration refuses, such as text after a number, could keep writing blanks until it hit `max_tokens` and return no call. Now the call closes.
- JSON strings and text arguments are never capped, and the cap applies per run, so no valid call is refused.
- `DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP=0` restores unbounded runs. The LaunchAgent forwards it.
