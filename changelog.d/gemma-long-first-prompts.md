### The second turn of a long Gemma 4 26B chat restores its first prompt again

- 0.11.2 stopped writing the unique end of a Gemma 4 26B prompt that only shares
  its beginning with others. The first prompt of a chat looks the same, so its
  second turn restored just the common beginning.
- Checkpoints deeper than 4,096 tokens are written again, where a second turn
  has the most to read. Shorter first prompts stay as in 0.11.2.
- `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES=0` still restores 0.11.0's writes.
