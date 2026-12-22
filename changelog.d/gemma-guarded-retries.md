### Gemma 4 retries after a refused tool call

- With `DARKBLOOM_GEMMA_FORMAT_RESAMPLE` or `DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY`
  on, a tool call that breaks its declared schema is retried once on the same Mac
  again. Since 0.11.0 the schema check refused the call first and no retry
  started. Both switches stay off by default. The retried call is checked before it
  leaves, and a second miss is refused.
