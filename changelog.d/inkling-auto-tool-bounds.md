### Inkling 2 Mini can hold integer tool arguments to their declared range

- With `DARKBLOOM_INKLING_AUTO_TOOL_BOUNDS=1` (off by default) and the `auto` tool grammar on, an Inkling 2 Mini integer
  argument whose schema declares both a lower and an upper bound (up to 1024 values) is held to that range while the
  call is generated, so a call can no longer carry a value outside it. This also holds for ranges inside arrays, unions
  and shared definitions, and for functions that are otherwise widened. The tool is shown to the model as declared and
  no argument is ever changed after the fact.
- Other bounds (one-sided, on decimal numbers, or wider ranges) are handled as before. Each request whose range is held
  logs one fixed notice line, naming nothing of the request.
