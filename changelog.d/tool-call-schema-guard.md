### No tool call leaves with arguments OpenRouter counts as a schema mismatch

OpenRouter validates every returned tool call against the request's own
`parameters` with `@cfworker/json-schema` (Draft 7). Gemma 4 was deranked for
schema mismatches; the TC harness reproduced 5.1 % of Gemma 4 and 9.2 % of
Qwen4-35B-A3B calls failing that check on 0.10.28.

- `DARKBLOOM_TOOL_CALL_SCHEMA_GUARD` (on; `0` restores the earlier rules): every
  call of every model is checked against the declaration as received before it
  leaves, formats and patterns asserted, also after the response started and
  without `strict`. A failing call is repaired where that keeps its meaning (an
  undeclared key under `additionalProperties: false` or a null optional key left
  out, an exact literal string read as the declared type, a unique
  case-insensitive enum match, a lone value wrapped as a one-item array, a
  repeated key read as JSON parsers read it, a null only OpenAPI `nullable`
  admitted on a string read as the empty string); otherwise it is refused while
  nothing has left (same-Mac retry or coordinator failover) and dropped after.
  `auto` calls leave whole once checked. Counted on `/metrics`
  (`darkbloom_tool_call_schema_failures_total{model,cause,action}`) and as
  `tool_call_schema_guard` telemetry.
- Under the guard the call grammars spell what the check asserts, so invalid
  arguments cannot be sampled: Gemma 4's (`auto` and forced) and the Qwen strict
  grammar (Qwen 3.5/4, Nemotron) hold every `format` OpenRouter's validator knows
  but `regex` (`date-time` with its offset, `date`, `time`, `uri`, `email`, …),
  and integer bounds.
- `DARKBLOOM_TOOL_ARGS_DRAFT7_NULLABLE` (Gemma 4 and Qwen4 by default): their
  checks and call grammars read `nullable: true` as Draft 7 does (no null); a
  declared null union still admits null.
- `DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR` and `DARKBLOOM_GEMMA_GRAMMAR_TEXT` now
  default on: Gemma 4 `auto` calls are held to the declarations as received
  (widened where the grammar cannot spell an assertion), and grammar-held
  strings can hold line breaks, tabs and `<`.
- With the SDK's `DARKBLOOM_GEMMA_HELD_START_AT_LIMIT_TEXT`, a held partial Gemma
  call start at the token limit is text, not a cut call.
