### The tool schema check refuses only on a decisive failure

- The schema check for `strict` tool calls, forced calls outside the compiled grammar, GLM-5.3-Flash answers and `json_schema` answers no longer refuses valid values because of an assertion it cannot decide.
- Before, a non-literal `pattern`, an unasserted `format` or an unresolved `$ref` counted as satisfied. So `not`, `oneOf` and `if` refused values OpenRouter's validator accepts; a Pydantic-style `oneOf` of `$ref`s refused every value. A client that did not stream got an error that every retry repeated.
- Now such an assertion is undecided and only a decisive failure refuses. Local `$ref`s are also resolved first, so their targets are checked.
- `DARKBLOOM_TOOL_SCHEMA_TRISTATE=0` restores the earlier check; the LaunchAgent forwards it.
