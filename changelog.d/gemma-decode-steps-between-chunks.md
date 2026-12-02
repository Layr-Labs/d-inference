### Gemma 4 keeps decoding while a long prompt arrives

- On a Mac serving Gemma 4, a request that is already generating no longer waits a whole 2,048-token prompt
  chunk for each chunk of a newly arriving prompt. After each such chunk the engine now runs two steps that
  only generate, so running requests get three generation steps per chunk instead of one. The arriving request's
  first token comes slightly later. A request served alone is unaffected, and output is the same.
  `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS` sets the number of steps (0 to 64);
  `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS=0` restores the previous behaviour.
