### A response with a `seed` ends with its last token

- A request that sends a `seed` gets its finish reason, usage and end of stream as soon as its answer is complete. In
  0.11.0 it waited until its prompt was saved to the prefix cache on disk: 7 to 13 s for three new 131K prompts together
  on Qwen4-35B-A3B, and about 0.5 s for one new 50K prompt. Requests without a `seed` already ended at once.
- The same seed and prompt still give the same output as before, also when the identical request arrives while the first
  one is still being saved.
- A follow-up sent during that save can't use the new entry yet: it restores an earlier one, if there is one, and reads
  the rest of the prompt again. Requests without a `seed` already worked this way.
- The memory and service share of an answered request stay reserved until its save ends.
- GLM-5.3-Flash, MiMo V2.6 and Nemotron Super still end a response after its save, and a pair of Macs is unchanged.
- `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION=0` restores the previous order for every request, for an
  installed service too.
