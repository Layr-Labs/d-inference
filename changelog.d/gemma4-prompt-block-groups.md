### Fewer GPU launches for long Gemma 4 prompts on M5 Ultra

- Equal attention blocks of a prompt go to the GPU in groups of four. Answers
  stay the same. `DARKBLOOM_GEMMA4_PREFILL_BLOCK_GROUP=0` sends each on its own,
  `4` groups them on other M5 chips too.
