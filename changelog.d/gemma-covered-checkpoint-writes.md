### Gemma 4 26B writes far fewer prompt checkpoints to the SSD

- 0.11.0 turned Gemma 4 26B's SSD prompt cache back on beside its draft model;
  0.10.28 had it off. A common beginning of 1,024 tokens then admitted a
  checkpoint at the unique end of every prompt that has it, about 115 MB each,
  which almost no later prompt restored.
- Up to 4,096 tokens, only the checkpoints inside the repeated prefix are
  written now, besides those of conversations and of prompts this Mac has seen
  before. Common prefixes are restored as before. Deeper checkpoints are still
  written, because the second turn of a chat with a long first prompt has the
  most to read.
- The second turn of a chat whose first prompt has up to about 5,000 tokens can
  restore less than in 0.11.0, so its first word comes later: 0.1 seconds after
  2,000 to 3,000 tokens in our tests, 0.3 seconds after 5,000.
- `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES=0` restores 0.11.0's writes.
