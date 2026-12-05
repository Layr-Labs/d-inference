### Gemma 4 byte-fallback tokens report their own byte in logprobs

- Gemma 4's byte-fallback tokens now report their own byte as `bytes`. Gemma's vocabulary spells a byte it has no piece for as `<0xNN>`; rare characters, some emoji and some CJK take such tokens. Before, each reported the three bytes of U+FFFD, so the answer could not be rebuilt from `bytes`.
- `DARKBLOOM_LOGPROB_BYTE_FALLBACK=0` restores the decoded text's bytes for those tokens only; the LaunchAgent forwards it.
