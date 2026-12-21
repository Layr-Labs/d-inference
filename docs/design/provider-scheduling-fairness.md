# Provider prefill/decode scheduling fairness

> Last updated: 2026-12-16

## Context

One provider model slot receives interactive short prompts, standard work and long prompts at once. The SDK
scheduler's own mixed-step fairness (mlx-swift-lm layer-slicing / prompt-chunk work) is downstream of which
requests the provider submits; the provider's bridge previously forwarded every ordinary request to the engine
immediately. A burst of long prompts can therefore fill the engine's running and waiting queues ahead of short
arrivals, while the coordinator's shared-Mac routing (BIG-04) only decides which Mac receives the request.

## Mechanism

`DARKBLOOM_PROVIDER_SCHED_FAIRNESS` is a default-on (`0`/`false`/`no`/`off` disables) admission gate in `EngineV2Bridge`:

- `ProviderSchedulingFairness.Controller` classifies each ordinary request by its actual tokenized prompt length:
  interactive (`<= shortPromptTokens`, default `2048`), standard (`< longPromptTokens`, default `8192`) or
  long prefill. Thresholds and the simultaneous long-prefill permit count (`1...4`, default `1`) are read once at
  engine construction through `DARKBLOOM_PROVIDER_SCHED_FAIRNESS_*` keys forwarded by the LaunchAgent.
- Interactive and standard requests bypass the gate and enter the engine in arrival order.
- Long prefills take at most `maxConcurrentLongPrefills` permits per model bridge. Further long prefills wait in a
  FIFO queue owned by the bridge actor (`ProviderSchedulingFairness.Controller.waiters`;
  `schedulingFairnessWaiters` is the continuation map keyed by request id). A permit releases when the request
  records its first token (its prefill is done), finishes, is refused before admission, or is cancelled; queued
  waiters promote FIFO, so no long prompt starves and short traffic never consumes a long-prefill slot.
- Owner local requests, loop-exit continuations (`EngineAdmissionPriority > 0`), calibration probes and
  `ProviderLoop.runClusterPairWarmup`'s canary bypass. The pair warm-up is marked by an internal task-local around
  the canary submission, not by its request-id prefix; caller-supplied ids cannot select a bypass. Bridge
  cancellation (`cancel`, `cancelIfOwned`), task cancellation, `shutdown` and the retained-fault fence wake
  queued waiters with `CancellationError` and clean pending-profile/cancellation bookkeeping. Admitted and promoted
  long prompts stay tracked until they register pending/active, so cancellation in that window is consumed before
  service admission and `requestsReleased` does not see the bridge idle. Duplicate submission is rejected while a
  request waits at the gate or is promoted before registration.
- The gate runs before any service allowance, KV reservation, prefix staging or engine submission. While a long
  prompt is parked, the bridge also releases the scheduler's prompt-preparation serving share under the
  submission's owner ID, so queued long prompts hold no serving-width capacity, service allowance, KV reservation
  or prefix staging; interactive and standard prompts can still prepare. A promoted submission later takes its
  ordinary service allowance (or is refused for capacity if the now-free width is occupied).
- The gate changes admission order and overlap only. It does not change tokenization, request contents, sampling
  parameters or KV accounting. Token/logit parity under the changed batch composition is unmeasured by this unit
  and remains a gate for enabling the feature; the offline benchmark models slot order and unit costs only.

## Rollback

Unset `DARKBLOOM_PROVIDER_SCHED_FAIRNESS` (or set any value other than `1`/`on`/`true`/`yes`). The configuration
resolves to nil at the next engine construction. With it off no controller exists, ordinary requests take no gate
wait, permit, timer or extra suspension, the added bookkeeping sets stay empty and no-op, and
`cbv2Request.priority` remains the parent value `EngineAdmissionPriority.current` (`0` for ordinary requests).
The LaunchAgent forwards the four keys when non-empty; an explicit empty value is omitted like unset, and both
resolve to the same off/default values as in the foreground process.

## Evidence and limits

- Policy, fallback and forwarding tests (including explicit `0` and explicit-empty LaunchAgent parity):
  `ProviderSchedulingFairnessTests`.
- Bridge integration tests (off parity, bypass and prefix spoof resistance, first-token/terminal release,
  stream teardown, refusal promotion, continuation priority, task/bridge cancellation, shutdown/fence, queued
  deadline profile/lookup finalization, promoted-window cancellation, no service/KV/preparation reservation while
  parked, preparation-share release, default environment): `EngineV2BridgeSchedulingFairnessTests`.
- Deterministic offline replay benchmark driving the production `Controller`:
  `SchedulingFairnessBenchmarkTests` (`swift test --filter SchedulingFairnessBenchmarkTests`). It prints a JSON
  `MODEL` report showing the tradeoff on a mixed workload (interactive TTFT protected, long prefills FIFO) and on a
  long-only burst (long TTFT serialized). It uses a unit-cost slot model, not hardware or weights.
- Hardware measurement on M5/M3, real-engine end-to-end mixed bursts, numeric/token parity under changed batch
  composition and full provider SwiftPM tests are UNRUN in this unit; no GPU lane was assigned. Enable only after
  those runs and a staged canary; ON readiness is not claimed, and long-only bursts are expected to lose aggregate
  long-prompt throughput.
- Composes with, and does not duplicate, mlx-swift-lm `CBv2MixedStepPromptChunkTests` (PR #643, SW-28) and the
  coordinator shared-Mac routing spread terms (platform PR #2816, BIG-04).
