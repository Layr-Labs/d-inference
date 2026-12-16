# Provider prefill/decode scheduling fairness

> Last updated: 2026-12-16

## Context

One provider model slot receives interactive short prompts, standard work and long prompts at once. The SDK
scheduler's own mixed-step fairness (mlx-swift-lm layer-slicing / prompt-chunk work) is downstream of which
requests the provider submits; the provider's bridge previously forwarded every ordinary request to the engine
immediately. A burst of long prompts can therefore fill the engine's running and waiting queues ahead of short
arrivals, while the coordinator's shared-Mac routing (BIG-04) only decides which Mac receives the request.

## Mechanism

`DARKBLOOM_PROVIDER_SCHED_FAIRNESS` is an opt-in, default-off admission gate in `EngineV2Bridge`:

- `ProviderSchedulingFairness.Controller` classifies each ordinary request by its actual tokenized prompt length:
  interactive (`<= shortPromptTokens`, default `2048`), standard (`< longPromptTokens`, default `8192`) or
  long prefill. Thresholds and the simultaneous long-prefill permit count (`1...4`, default `1`) are read once at
  engine construction through `DARKBLOOM_PROVIDER_SCHED_FAIRNESS_*` keys forwarded by the LaunchAgent.
- Interactive and standard requests bypass the gate and enter the engine in arrival order.
- Long prefills take at most `maxConcurrentLongPrefills` permits per model bridge. Further long prefills wait in a
  FIFO queue owned by the bridge actor (`schedulingFairnessWaiters`). A permit releases when the request records
  its first token (its prefill is done), finishes, is refused before admission, or is cancelled; queued waiters
  promote FIFO, so no long prompt starves and short traffic never consumes a long-prefill slot.
- Owner local requests, loop-exit continuations (`EngineAdmissionPriority > 0`), calibration probes and pair
  warm-ups bypass. Bridge cancellation (`cancel`, `cancelIfOwned`), task cancellation and `shutdown` wake queued
  waiters with `CancellationError` and clean pending-profile/cancellation bookkeeping; duplicate submission is
  rejected while a request waits at the gate.
- The gate runs before any service allowance, KV reservation, prefix staging or engine submission, so a waiting
  long prompt holds no memory or capacity reservation. It changes admission order and overlap only; prompt tokens,
  sampling parameters, KV accounting and engine numerics are untouched, so output tokens remain exact.

## Rollback

Unset `DARKBLOOM_PROVIDER_SCHED_FAIRNESS` (or set any value other than `1`/`on`/`true`/`yes`). The configuration
resolves to nil at the next engine construction; none of the gate code runs and `cbv2Request.priority` remains the
parent value `EngineAdmissionPriority.current` (`0` for ordinary requests).

## Evidence and limits

- Policy, fallback and forwarding tests: `ProviderSchedulingFairnessTests`.
- Bridge integration tests (off parity, bypass, first-token/terminal release, cancellation, refusal promotion,
  continuation priority): `EngineV2BridgeSchedulingFairnessTests`.
- Deterministic offline replay benchmark driving the production `Controller`:
  `SchedulingFairnessBenchmarkTests` (`swift test --filter SchedulingFairnessBenchmarkTests`). It prints a JSON
  `MODEL` report showing the tradeoff on a mixed workload (interactive TTFT protected, long prefills FIFO) and on a
  long-only burst (long TTFT serialized). It uses a unit-cost slot model, not hardware or weights.
- Hardware measurement on M5/M3 is UNRUN in this unit; no GPU lane was assigned. Enable only after an assigned
  hardware ABBA run and a staged canary, and expect long-only bursts to lose aggregate long-prompt throughput.
- Composes with, and does not duplicate, mlx-swift-lm `CBv2MixedStepPromptChunkTests` (PR #643, SW-28) and the
  coordinator shared-Mac routing spread terms (platform PR #2816, BIG-04).
