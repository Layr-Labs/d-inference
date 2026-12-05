### Qwen4-35B-A3B keeps short requests generating beside a long prompt

- While Qwen4-35B-A3B prefills a long prompt, requests that are already generating now get four steps of their own after each chunk of it, instead of one step per chunk. Beside a 441K-token prompt, a short request generates at 11.4 tokens/s instead of 2.4 (about 29 with MTP), and the long prompt's first token comes about 2.9 s later. Every request's output is unchanged, and a request served alone is as fast as before. Flash-Next is unchanged.
- `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS=0` restores one step per chunk; `1` to `64` sets the count, for Flash-Next too. The LaunchAgent forwards it.
