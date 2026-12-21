### Inkling 2 Mini holds automatic tool calls to their declarations by default

- An Inkling 2 Mini `tool_choice` `auto` request with declared tools now samples every call message under a grammar by
  default: only a declared function's name, and one JSON body its schema takes. A call can no longer name an undeclared
  function, fail to parse or break its schema, including a call that follows streamed reasoning, which the check before
  the response starts could not reach. The model still chooses whether to call.
- A request the grammar declines is served as before: a schema outside the compiled subset, media, `logprobs`, a JSON
  `response_format`, a Mac with an Inkling thought budget, a cluster pair or a native-tracked engine.
- `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR=0` (or `off`, `false`, `no`) restores the earlier behaviour: calls are sampled
  freely and checked before the response starts. The LaunchAgent passes the switch through.
