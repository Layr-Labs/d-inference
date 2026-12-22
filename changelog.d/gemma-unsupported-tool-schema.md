### Clearer error for Gemma 4 tool definitions

- A Gemma 4 request with a very large tool definition that is also malformed now
  fails with "Tool schema not supported" (`tool_schema_unsupported`) instead of a
  chat template error. Large definitions that work today still work, and other
  template errors are unchanged. Requests with images keep the earlier error.
- `DARKBLOOM_GEMMA_TOOL_SCHEMA_REFUSAL=0` restores the earlier error.
