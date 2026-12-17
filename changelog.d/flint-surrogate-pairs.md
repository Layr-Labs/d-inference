### Structured outputs

- Constrained JSON answers can no longer contain a lone surrogate escape such as `"\ud800"`. The answer check's decoder refuses one, which `JSON.parse` would accept, so such an answer was refused with a 422 although the grammar itself had produced it.
- The grammar now admits `\uXXXX` escapes exactly as the decoder reads them: a high surrogate only together with its low surrogate.
- `DARKBLOOM_FLINT_SURROGATE_PAIRS=0` restores the earlier grammar; the LaunchAgent forwards it.
