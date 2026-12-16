### Provider tool-call and structured-output schema robustness

- Gemma 4's last-line tool-schema repair coerces a mapping `items.type` that is not a string or a list of strings to a renderable type, so a request at the shared normalizer's node budget no longer fails the served template.
- Widened Qwen tool-call grammars hold nested integer fields to integer JSON syntax instead of admitting fractional spellings the validator rejects.
- New default-off `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED=1` post-validates widened Qwen JSON answers against the caller's original `response_format` schema; unset keeps best-effort, never-refused widened answers.
- Added seeded CPU-only adversarial fuzz suites for Gemma 4 and Qwen 4 tool schemas, call grammars, streamed partial/malformed frames, token-limit truncation and argument repair.
