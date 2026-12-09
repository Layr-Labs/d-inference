### Qwen4-35B-A3B logprobs without a thinking control answer at once

- A Qwen4-35B-A3B chat request that asks for `logprobs` and sets no thinking control now uses the no-thinking prompt. A small `max_tokens` therefore returns answer tokens with their logprobs. Before, a 64-token request could end inside the model's default reasoning (`finish_reason` `length`) with no answer and no logprob entries.
- Any thinking control keeps its meaning: `enable_thinking` (or its `chat_template_kwargs` spelling), `reasoning_effort`, `reasoning.enabled`, `reasoning.effort` and `reasoning.max_tokens`. A request that asks for reasoning still reasons; its logprobs still cover the answer only.
- `DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF=0` keeps thinking on by default, as before; the LaunchAgent forwards it.
