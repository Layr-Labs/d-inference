### Qwen4 image requests start sooner on a Mac that serves only Qwen4

- On an M5 Ultra that serves only Qwen4-35B-A3B, image requests now read the last two pieces of their prompt in one step too, and so do prompts that arrive while other requests write, if the last piece has at most 640 tokens. The writing requests' longest pause during such a prompt grows a little, in our tests to up to about 0.23 s. Answers stay the same.
- `DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES=0` and `DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE=0` turn it off, also in the installed service.
