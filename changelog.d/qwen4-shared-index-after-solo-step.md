### Qwen4-35B-A3B keeps its index current when requests share a step

- Qwen4-35B-A3B requests below 2,048 tokens that run together keep the index for
  long contexts in one shared copy. When a request ran on its own for a step and
  then joined the others again, the shared copy could miss its latest tokens. The
  index is first read past 2,048 tokens, prompt and answer together, so an answer
  that grew past that point could continue differently than it should. The shared
  copy is now rebuilt after such a step.
- Versions 0.10.23 to 0.11.1 are affected. A request that ran on its own
  throughout, a prompt that already had more than 2,048 tokens, and other models are not.
