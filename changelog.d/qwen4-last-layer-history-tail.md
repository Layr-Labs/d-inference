### Qwen4 prompts skip last-layer work that is never read

- With drafting on, a long Qwen4-35B prompt ran the last layer's attention and experts for every token, although drafting keeps only the newest 512. M5 Macs now run them for those tokens only, so long prompts are read a little faster. Answers are unchanged. `DARKBLOOM_QWEN4_LAST_LAYER_HISTORY_TAIL=0` restores the old path.
