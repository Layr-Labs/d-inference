### Faster Gemma 4 prompts on M5 Ultra

- Turns `DARKBLOOM_GEMMA4_NAX_GROUP32` on for M5 Ultra, so Gemma 4 26B QAT reads
  prompts with the accelerator kernel for experts stored in groups of 32. Set it
  to `0` for the previous kernel.
