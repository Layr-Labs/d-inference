<!--
> Last updated: 2026-12-12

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

## Operator controls

The Gemma checks and reasoning hold are on by default. To disable them individually, set
`DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS=0` or `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD=0`.
`DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS=2` restores the previous scheduling interval.
The optional Gemma schema-reading switches have no effect with the SDK bundled in this candidate.
