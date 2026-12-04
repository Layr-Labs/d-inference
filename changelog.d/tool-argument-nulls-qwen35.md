### Tool calls read a null-only parameter as null on Qwen 3.5 35B

- On by default for Qwen 3.5 35B (`qwen3.5-35b-a3b`) too, as for Qwen 3.6: its XML call parser reads a schema's JSON `null` (`enum: [null]`, `const: null`, an OpenAI `strict` nullable enum) as null instead of the text `"null"`.
- Other models, Qwen 3.5 9B included, stay off by default.
- `DARKBLOOM_TOOL_ARGUMENT_NULLS=0` (any value other than `1`, `true`, `yes` or `on`) turns it off for every model, Qwen 3.5 35B included.
