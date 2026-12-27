### Qwen4 prompts over 2,048 tokens start sooner on a Mac that serves only Qwen4

- On an M5 Ultra that serves only Qwen4-35B-A3B, a request that arrives alone reads the last two pieces of its prompt in one step and the experts once for both, and the pieces no longer wait after every sparse layer. In our tests, the first word came about 5% sooner for prompts of 2,176 to 4,096 tokens and about 4% sooner up to 6,143, so it counts for less with longer prompts. Prompts above 6,143 tokens were not measured. Shorter prompts, Macs that serve other models too, and other chips are unchanged. Answers stay the same.
- `DARKBLOOM_QWEN4_PROMPT_PAIR=0` and `DARKBLOOM_QWEN4_PREFILL_SHORT_RANGE_AHEAD=0` turn it off, also in the installed service.
