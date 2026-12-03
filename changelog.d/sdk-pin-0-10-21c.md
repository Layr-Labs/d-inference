### Tool-call parsing fixes and opt-in Gemma 4 M5 decode kernels from the SDK

- The SDK's Gemma 4 tool-call parser keeps declared object keys (keys with commas included) and arguments inside nested nullable containers. Its Qwen XML parser reads parameters through local schema references and keeps integer values of maps declared with integer `additionalProperties`.
- The SDK's chat and Responses wire keeps top-level argument names a parser supplies in order, even ones Swift compares as equal, and can settle a Gemma frame that the output limit interrupts without losing the complete calls before it.
- Gemma 4 text checkpoints restore on the same prefill boundaries as a cold prefill.
- `DARKBLOOM_GEMMA4_FUSED_NORMS=1` opts Gemma 4 decode on M5 Macs into checked fused kernels (norms, attention prologue, expert routing, GeGLU, expert sum) that keep the output bits. Off by default. `DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE=0`, `DARKBLOOM_GEMMA4_FUSED_ROUTING=0`, `DARKBLOOM_EXACT_GEGLU=0` and `DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM=0` each turn one component off. The launchd job forwards all five.
