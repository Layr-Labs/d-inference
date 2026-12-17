### Qwen4-35B-A3B holds its tool calls to their declarations by default

- Qwen4-35B-A3B's tool calls now follow their declared schemas as they are generated, `auto` and forced alike. Each call names a declared function, uses only declared parameters with the required ones present, and gives each value a type the schema allows. In measured OpenRouter-style traffic, calls that fail schema validation fell from 18.8% to 9.4% for `auto` choices and from 39.3% to 14.3% for forced ones.
- Reasoning and text outside a call are unchanged and still speed up with MTP. A call itself decodes without drafting, which adds about 0.1 s per call and slows a neighbouring request while the two overlap.
- Every other model keeps the earlier default (off). `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR=0` restores Qwen4's calls as generated; `=1` still turns the grammar on for every supported model.
- String formats and decided patterns stay off.
