### Reasoning and tool-call channels

- The provider's native channel splitter (Qwen 3.x/4, MiMo, Flint, GLM, Nemotron) now finds its markers (`<think>`, `</think>`, `<tool_call>`, `<function=`, a frame's end tag) by Unicode scalar. Before, a prepend mark such as U+0600 just before `</think>` joined the `<` into one character and hid the marker, so the answer and its tool calls stayed in the reasoning. A combining mark after a marker's `>` now stays with the text after it. `DARKBLOOM_NATIVE_SPLITTER_SCALAR=0` restores the earlier search; the LaunchAgent forwards it.
