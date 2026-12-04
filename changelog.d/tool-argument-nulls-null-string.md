### Tool calls keep a "null" string the schema lists

- With `DARKBLOOM_TOOL_ARGUMENT_NULLS` on (the default for Qwen 3.6 and Qwen 3.5 35B), a parameter whose schema lists the string `"null"` as an `enum` or `const` value keeps its declaration as before, so a Qwen XML call's `null` there stays the string `"null"` instead of becoming JSON null. Other parameters of the same tool, null-only ones included, still read `null` as null.
- Where that listing is reached through a `$ref`, the whole tool keeps its declarations as before.
- A null admitted by type (`type: ["string", "null"]`, `nullable: true`) reads `null` as null, with the switch on or off.
