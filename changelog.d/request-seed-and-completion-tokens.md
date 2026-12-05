### Requests

- A negative integer `seed` (for example `-1`) no longer fails the request with a 400. It is read as its 64-bit two's-complement value, so the same seed still gives the same output. `DARKBLOOM_SEED_ANY_INTEGER=0` restores the 400.
- `max_completion_tokens` is now honored as the output limit on every chat request; with `max_tokens` the smaller of the two applies, and `usage` and a `length` finish follow it. Before, the coordinator relay ignored it outside blind requests. `DARKBLOOM_MAX_COMPLETION_TOKENS=0` restores the earlier reading.
