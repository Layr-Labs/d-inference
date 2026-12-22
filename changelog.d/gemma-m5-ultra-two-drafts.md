### Gemma 4 26B writes faster again on M5 Ultra

- On M5 Ultra, a Gemma 4 26B QAT request that decodes alone drafts two tokens every round again, as in 0.10.28. In 0.11.0
  it decided from measured time and skipped about two thirds of the rounds: 148 tokens a second instead of 162 on
  0.10.28, with both Gemma and Qwen4 loaded.
- Its draft length no longer depends on timing, so the same seeded request no longer changes its text for that reason.
- Two or more Gemma requests at once, prompts over 16,384 tokens and every other chip are unchanged.
- `DARKBLOOM_GEMMA4_REQUEST_PROBE=1` restores 0.11.0's choice on M5 Ultra, for an installed service too.
