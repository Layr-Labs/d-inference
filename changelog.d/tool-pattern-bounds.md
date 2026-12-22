### Bounded tool schema pattern work

- Tool-call and answer schema checks bound the work a `pattern` costs: a pattern that repeats a body adding nothing (`()`, `a{0}`) compiles once instead of once per count, a compilation that visits more than 32,768 nodes is undecided, concurrent checks of one pattern share one compilation, one verdict's pattern checks share a 16-million-step budget that also pays each check's compilation, and a check in a cancelled request stops. Past a bound a pattern stays undecided, as before.
- Arguments read under a schema that admits a JSON literal beside a string test that schema's `pattern` with a bounded budget per value; a test past it is undecided and the value keeps its text.
- A Qwen 3.5, Qwen 4 or Gemma 4 model refuses a requested `tool_call_parser` that does not read its own calls under every `tool_choice` that reads calls, not only `required` and named.
