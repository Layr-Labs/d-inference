### Read long Qwen4 prompts in arrival order

- Adds `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL` (off by default, forwarded to an
  installed service). When several long Qwen4-35B-A3B prompts overlap, it reads
  them one at a time in the order they arrived instead of side by side. On a Mac
  that serves only Qwen4-35B-A3B, prompts of up to 16,384 uncached tokens go
  ahead of them, and a long prompt is never passed by more than that many tokens
  at a time; beside other models, a shorter prompt can still wait until the long
  ones before it are read, as in 0.11.0. Prompt chunks, and so answers, don't
  change. `0` turns it off.
