### Inkling 2 Mini can keep tool names when a schema is outside its grammar

- With `DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS=1` (off by default) and the `auto` tool grammar on (`DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR=1`, off by default), an Inkling 2 Mini
  request that declares a function with a schema feature outside the compiled subset (for example `format`, `pattern`,
  string lengths or numeric bounds) no longer loses the grammar for every function. That function's calls keep its
  declared name and always parse, with any JSON object as their arguments, checked against its schema as before; the
  other functions keep their schema grammar.
- Each such request logs one fixed notice line, naming nothing of the request.
