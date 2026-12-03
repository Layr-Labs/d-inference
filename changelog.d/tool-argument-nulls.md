### Tool calls read a null-only parameter as null on Qwen 3.6

- A text tool-call parser can read a schema's JSON `null` (`enum: [null]`, `const: null`) as null. Before, or with the switch off, a parameter that admits only null through `enum: [null]` (directly or through a local `$ref`), or an OpenAI `strict` nullable enum, kept a model's `null` as the text `"null"` on Qwen 3.6's XML calls, so the returned call broke the caller's schema, or a `strict` call was refused.
- On by default for Qwen 3.6 only (`qwen3.6-35b-a3b`, `qwen3.6-35b-a3b-vl-mtp-mxfp8`); off by default for every other model.
- When set, `DARKBLOOM_TOOL_ARGUMENT_NULLS` decides for every model: `1` (or `true`, `yes`, `on`) turns it on, any other value turns it off, Qwen 3.6 included.
