### Native Qwen4 encoder reuses repeated segments

- The native Qwen4-35B-A3B encoder reuses the token IDs of long segments (message contents, tool schemas, tool results) it tokenized before in the same prompt-cache scope, so a re-sent conversation is not tokenized again (a 72K-token prompt took about 120 ms); prompts are unchanged. `DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE=0` turns it off; the LaunchAgent forwards it.
