### Tool-call argument grammar for Qwen4 (off by default)

- `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR=on` holds every `auto` tool call of the native Qwen4 builds to its declaration in the sampler: once `<tool_call>` opens, the function must be a declared tool, its parameters declared ones with the required ones present, and each value one the parser reads as an argument of the declaration widened to what the grammar can spell (value assertions such as `pattern` or `minimum` are left to the model). Reasoning and text outside calls are sampled with no mask, so output before a call is identical to the switch off. Off by default.
- The Qwen4 engines then draft through reasoning and text (constraint spans); a call frame decodes without drafting.
- Under the same switch a forced (`required` or named) Qwen4 call is held the same way: reasoning free, then only declared call frames with their arguments held, and an end only after a call.
