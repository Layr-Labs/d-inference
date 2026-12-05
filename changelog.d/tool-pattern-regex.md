### Tool calls and structured outputs

- The schema check for `strict` tool calls, checked `auto` calls, forced calls outside the compiled grammar and `json_schema` answers now decides a regular-expression `pattern` as OpenRouter's validator does: `new RegExp(pattern, "u").test(value)`. Before, only literal patterns were checked, so a call whose string missed a pattern like `^[A-Z]{3}$` or `^\d+$` was served although OpenRouter counts it as a schema mismatch.
- The check uses a backtracking-free subset of JavaScript's `u` mode, so a hostile pattern cannot make it slow. Lookaround, backreferences, named groups and `\p{...}` are still not checked.
- `DARKBLOOM_TOOL_PATTERN_REGEX=0` restores literal-only checking; the LaunchAgent forwards it.
