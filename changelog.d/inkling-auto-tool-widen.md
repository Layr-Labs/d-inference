### Inkling 2 Mini can hold a tool call to a widened schema

- With `DARKBLOOM_INKLING_AUTO_TOOL_WIDEN=1` (off by default) and the `auto` tool grammar on (`DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR=1`, off by default), an Inkling 2 Mini function
  whose schema uses a feature outside the compiled subset (for example `format`, `pattern`, string lengths or numeric
  bounds) is held to that schema without those value assertions: its name, structure, types, enums and required keys
  stay held, and a dropped assertion is checked against the declaration as before. A function no rewrite can widen keeps
  only its name with `DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS`, else the request is served as before.
- Each such request logs one fixed notice line, naming nothing of the request.
