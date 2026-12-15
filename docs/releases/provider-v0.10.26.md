<!--
> Last updated: 2026-12-14

The GitHub release notes of provider v0.10.26 (scripts/provider_release_notes.py publishes this file).
-->

Gemma 4 checks more tool calls before sending them to the caller. Qwen4-35B-A3B starts the next
chunk of a long prompt sooner when other requests are generating replies.

## What changed

- **Gemma 4 tool calls.** Where arguments are checked, the provider now also checks string formats
  and patterns. If a forced call uses a schema the grammar could not enforce in full, the provider
  checks the completed call against the original schema before sending it. This can delay the first
  byte, but lets an invalid call be refused before any part of it reaches the caller.
- **Gemma 4 automatic tool choice.** On requests through the coordinator, the provider briefly holds
  reasoning so it can check a following tool call before the response starts. The hold lasts at most
  five seconds and ends at least four seconds before the first-content deadline.
- **Qwen4-35B-A3B under load.** Between prompt chunks, the provider now gives other replies one
  decode-only step instead of two. This can shorten the wait for the first token of a long prompt
  at the cost of slower streaming for a reply already in progress. It does not change concurrency limits.
- **Concurrent Qwen4 replies on M5 Max and M5 Ultra.** When two or more rows decode together, the provider
  skips speculative drafts. A single decoding row can still use speculative decoding. This was measured on
  Qwen4-35B-A3B (`qwen4_moe`) and also applies to Flash-Next when unset because the threshold is process-wide.
- **Inkling 2 automatic tool calls.** Providers receiving original tool declarations can check
  later calls even after reasoning or an earlier call has streamed. A later violation ends the
  stream with an error. This check is off by default.
- **First-token forecasts.** When the optional fixed-grid finishing policy is enabled, the SDK
  accounts for waiting prompts and displaced work. It can decline to estimate a time when the
  remaining work is uncertain. The policy stays off by default.

## Operator controls

The Gemma checks and reasoning hold are on by default. To disable them individually, set
`DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS=0` or `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD=0`.
`DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS=2` restores the previous scheduling interval.
On M5 Max and M5 Ultra, `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS` defaults to `2` when unset (measured on
Qwen4-35B-A3B; also applies to Flash-Next). Other chips keep the SDK defaults (`4` for Qwen4-35B-A3B
`qwen4_moe`, `5` for Flash-Next and other Qwen4 targets). The installed service forwards exact overrides
`4` (restoring 0.10.25's A3B threshold) and `5` (restoring Flash-Next and other Qwen4 targets).
`DARKBLOOM_INKLING_VALIDATE_EVERY_AUTO_CALL=1` enables the later-call check when the existing
Inkling automatic tool-call check is enabled. Validation under this opt-in fails closed beyond a
12-level schema nesting depth or a 20,000-node evaluation budget per call (or on an unresolved
`$ref`), refusing calls whose arguments cannot be checked within those bounds.
The optional Gemma schema-reading switches have no effect with the SDK bundled in this candidate.
