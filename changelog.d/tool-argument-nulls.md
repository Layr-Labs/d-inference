### Tool calls can read a null-only parameter as null (opt-in)

- New, off by default: with `DARKBLOOM_TOOL_ARGUMENT_NULLS=1` (or `true`, `yes`, `on`), a text tool-call parser reads a schema's JSON `null` (`enum: [null]`, `const: null`) as null. Without it, a parameter that admits only null through `enum: [null]` (directly or through a local `$ref`), or an OpenAI `strict` nullable enum, kept a model's `null` as the text `"null"` on Qwen 3.6's XML calls, so the returned call broke the caller's schema, or a `strict` call was refused.
