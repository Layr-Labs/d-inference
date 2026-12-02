### Inkling 2 Mini declined reasoning: a switch to answer at once, off by default

- An Inkling 2 Mini request that declines its reasoning (`reasoning.exclude: true` or `include_reasoning: false`) is now recognised. The request's profile reports `reasoning_declined`.
- `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL=1` (or `true`, `yes`, `on`) serves such a request as thinking off on a Mac, whatever it asked for thinking. Any thought is withheld, and the reply starts at once as a thinking-off request's does: with the answer (or, with `auto` tools, a call), and with a forced call only when `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL` is on too (off by default).
- Off by default: the caller may have asked for that thought, and skipping it can change the answer. Unset, or any other value, serves the request as it asked, as before.
