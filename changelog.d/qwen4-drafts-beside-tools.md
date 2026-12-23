### Qwen4 keeps drafting beside tool calls and JSON answers

- On an M5 Ultra, three or more Qwen4-35B-A3B requests that are answered together no longer stop drafting words ahead as soon as one of them writes a tool call or a JSON answer. The answers don't change.
- `DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS=0` brings the old rule back, also in the installed service. Other chips are unchanged.
