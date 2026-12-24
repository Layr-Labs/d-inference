### Qwen4 image requests start sooner on a Mac that serves only Qwen4

- On an M5 Ultra that serves only Qwen4-35B-A3B, image requests now read the last two pieces of their prompt in one step too, and so do prompts that arrive while other requests write, if the last piece has at most 640 tokens. In our tests, five requests each, the first word of a request with seven pictures came 44 ms sooner beside one writing request (489 to 445 ms) and 55 ms sooner beside two (524 to 469 ms). The writing requests' longest pause during such a prompt grows from about 0.17 to 0.22 s. Answers stay the same.
- `DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES=0` and `DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE=0` turn it off, also in the installed service.
