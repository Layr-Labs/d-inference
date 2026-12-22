### Qwen4-35B-A3B reads prompts beside other models as in 0.11.0 on M5 Ultra

- Where an M5 Ultra serves Qwen4-35B-A3B together with other models, the new speed settings keep 0.11.0's prompt chunks: 4,096 tokens, one chunk a step. So a prompt of up to 4,096 tokens is still read in one step, also while the other model is busy, and prompts are cut where 0.11.0 cuts them there. `DARKBLOOM_QWEN4_SHARED_STEP_TOKENS=2112` reads 2,048-token chunks, as where Qwen4 is served alone, for Qwen4 only.
