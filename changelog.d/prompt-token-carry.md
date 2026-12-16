### Exact prompt token carry from the coordinator sidecar (default off)

- Consume the coordinator's sealed `_darkbloom_prompt_tokens` member (exact prompt token IDs plus rendered-prompt SHA-256) after verifying the digest against the provider's own rendered chat prompt, skipping local tokenization on a verified match and falling back to the unchanged scoped prompt-token cache and stock tokenizer path on any missing or mismatched carry.
- Add the default-off `DARKBLOOM_PROMPT_TOKEN_CARRY` provider switch (read once per process, forwarded by the LaunchAgent, ignored for blind requests and Qwen4/Gemma 4 native renderer routes) and the standalone incremental byte-level detokenization core with parity tests.
