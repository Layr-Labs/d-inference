### Reasoning and tool-call markers next to Unicode marks

- The provider's stream splitters and filters now find their markers by Unicode scalar. That covers the native channel splitter (Qwen 3.x/4, MiMo, Flint, GLM, Nemotron); the GPT-OSS final-header filter and call recovery; the Diffusion Gemma and Nemotron Super reasoning channels; the router's cut checks; and the loop guard.
- Before, a prepend mark such as U+0600 just before `</think>`, `<channel|>` or `<tool_call>`, or a combining mark just after a marker's `>`, merged with it into one character and hid it. The answer and its tool calls stayed in the reasoning, or a GPT-OSS answer starting with a combining mark came back empty.
- The marks themselves are kept, each on its own side of the marker.
- `DARKBLOOM_PROVIDER_SCALAR_MARKERS=0` restores the earlier searches; the LaunchAgent forwards it.
