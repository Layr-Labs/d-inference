### Tool schema `pattern` is checked as OpenRouter's validator checks it (opt-in)

- New opt-in, `DARKBLOOM_TOOL_PATTERN_REGEX=1` (off by default, like `DARKBLOOM_TOOL_ARGUMENT_FORMATS`): the schema check for `strict` tool calls, checked `auto` calls, forced calls outside the compiled grammar and `json_schema` answers decides a regular-expression `pattern` as OpenRouter's validator does, `new RegExp(pattern, "u").test(value)`. Unset, only literal patterns are checked, as before, so a call whose string misses a pattern like `^[A-Z]{3}$` is still served.
- The check uses a backtracking-free subset of JavaScript's `u` mode, so a hostile pattern cannot make it slow. Lookaround, backreferences, named groups and `\p{...}` are not checked either way.
- The LaunchAgent forwards the switch.
