### Inkling 2 Mini declined reasoning answers at once (on by default)

- An Inkling 2 Mini request that declines its reasoning (`reasoning.exclude: true` or `include_reasoning: false`) is now recognised. The request's profile reports `reasoning_declined`.
- With `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL` on (the default), such a request is served as thinking off, whatever it asked for thinking. Any thought is withheld, and the reply starts at once as a thinking-off request's does: with the answer (or, with `auto` tools, a call), and with a forced call only when `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL` is on too (also the default).
- Measured on an M5 Ultra (50 requests a side): first content 88 ms instead of 383 ms (−77 %), the whole answer 126 ms instead of 393 ms; every answer valid and correct both ways.
- The caller may have asked for that thought, and skipping it can change the answer: `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL=0` (or `false`, `no`, `off`) serves the request as it asked, as before.
