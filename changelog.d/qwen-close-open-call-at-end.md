### Qwen tool-call framing

- After a natural stop with complete arguments, the provider can supply missing function and call closing tags. An incomplete parameter or a token-limit cut stays incomplete. Schema validation still applies.
- `DARKBLOOM_QWEN_CLOSE_OPEN_CALLS=0` restores refusal for missing closing tags.
