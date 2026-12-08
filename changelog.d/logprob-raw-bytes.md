### Logprob `bytes` are each token's own bytes

- A logprob entry's `bytes` are now the token's own bytes for byte-level BPE models (Qwen and GPT-style vocabularies), in `top_logprobs` too. Before, a token that cut a multi-byte character (CJK, emoji, accented letters) reported the three bytes of U+FFFD, so a client rebuilding the text from `bytes`, as OpenAI's contract allows, got replacement characters.
- `token` is unchanged: for a partial character it is still the lossy decoded text, as OpenAI's is.
- `DARKBLOOM_LOGPROB_RAW_BYTES=0` restores the decoded text's bytes; the LaunchAgent forwards it.
