### Earlier first words for Qwen4-35B-A3B beside other models on M5 Ultra

- Where an M5 Ultra serves Qwen4-35B-A3B together with other models, requests that are already writing get a step of their own after each 4,096 tokens of an arriving prompt instead of each 2,048, so a prompt of 2,049 to 4,096 tokens is read without a pause in between. Prompts are cut where they were, and answers stay the same. `DARKBLOOM_QWEN4_SHARED_HOLD_SPAN=2048` brings the step after every 2,048 tokens back.
