### Faster Gemma 4 prompts on M5 GPUs

- Gemma 4 puts its expert rows back in order, weights and sums them in one GPU
  launch instead of three while it reads a prompt. Answers stay the same.
  `DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION=0` restores the previous steps.
