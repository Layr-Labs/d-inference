### Errors

- A prompt that fills one Mac's context window is now reported to the coordinator as a cluster pair reports the same limit (`capacity` / `request_exceeds_context`). OpenRouter therefore gets the coordinator's `oversized_request` answer for both, instead of a generic 400 `invalid_request_error` from one Mac.
- The Mac's own API still answers 400 `context_length_exceeded`.
- `DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR=0` restores the earlier frame; the LaunchAgent forwards it.
