### Gemma 4 26B on M5 Ultra drafts by a fixed rule again

- On M5 Ultra, a Gemma 4 26B QAT request that decodes alone drafts two tokens every round again, as in 0.10.28. In 0.11.0
  it decided from measured time and skipped about two thirds of the rounds. In our lab test, with Qwen4 loaded too, that
  wrote 148 tokens a second against 162 on 0.10.28. How much a request gains depends on how many drafts its text accepts.
- Its draft length no longer depends on timing, so the same seeded request no longer changes its text for that reason.
- Two or more Gemma requests at once, prompts over 16,384 tokens and every other chip are unchanged.
- `DARKBLOOM_GEMMA4_REQUEST_PROBE=1` restores 0.11.0's choice on M5 Ultra, for an installed service too.
