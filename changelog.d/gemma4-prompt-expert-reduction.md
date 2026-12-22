### Fewer GPU launches for Gemma 4's experts on M5 Ultra

- Gemma 4 puts its expert rows back in order, weights and sums them in one GPU
  launch instead of three while it reads a prompt. Answers stay the same.
  `DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION=0` restores the previous steps, `1`
  turns it on for other M5 chips, where its speed isn't measured.
