### Gemma 4 26B writes far fewer prompt checkpoints to the SSD

- 0.11.0 turned Gemma 4 26B's SSD prompt cache back on beside its draft model;
  0.10.28 had it off. A common beginning of 1,024 tokens then admitted a
  checkpoint at the unique end of every prompt that has it, about 115 MB each,
  which almost no later prompt restored.
- Only the checkpoints inside the repeated prefix are written now, besides
  those of conversations and of prompts this Mac has seen before. Common
  prefixes are restored as before.
- `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES=0` restores 0.11.0's writes.
