# Two-Mac layer-stage serving prototype

> Last updated: 2026-12-16

This page records the offline ARCH-05 prototype for two-Mac layer-stage serving
of long-context Qwen4-35B-A3B and Gemma 4 26B workloads. The module is
**unwired and default off**: no provider or worker dispatch imports it, and the
existing cluster, single-Mac and provider paths are unchanged.

## Baseline and target

Measured cluster evidence before this prototype:

- The published Gemma pair scores 68–71 output tok/s against 81 tok/s solo, and
  two-Mac tensor parallel (TP) shares are planned 1:1, so the slower Mac sets
  the pace ([two-Mac provider guide](../provider/two-mac-cluster.md)).
- Pipeline serving at B=1 is serial (0.99x public); the 8-lane Gemma pair
  reaches 182.3 aggregate tok/s (22.8/lane) with TTFT 1.84–1.94x later because
  chunks drain through ranks without overlap. Prior synthesis found no
  cross-Mac exact match across 956 compared runs and left Qwen4 unapproved for
  cluster serving.
- The cluster worker supports two ranks. [Qwen4-35B-A3B](../reference/qwen4-35b-a3b-support.md)
  has no cluster adapter or approval in the base tree.

The prototype targets the two places a pair can still help without pretending
decode becomes 10x faster:

1. **Long-prompt TTFT and mixed-load utilization.** Overlap prompt chunks and
   decode work across the layer cut, and admit a short request while a long
   prompt prefills.
2. **Capacity unlock and exact failure handling.** Split weights and request
   state across two Macs so a long context fits when one Mac's free memory does
   not, while keeping token output exact and defining a deterministic solo
   fallback when a handoff fails.

The root cause of the decode ceiling is bandwidth: every decoded token still
needs all layers' weights read, so partitioning layers across two Macs cannot
beat a single faster Mac for raw B=1 decode. Qwen4's hybrid state also mixes
per-layer fixed GDN state with QSA KV and an indexer sidecar: at 1M context the
linear-attention state alone is modeled at 23.36 GiB plus 19.94 GiB estimated
weights, which does not fit a tight 32 GiB free-memory budget on one Mac but
does across two ranks.

## Prototype layout

| Concern | Implementation |
|---|---|
| Model geometry, cuts, memory and context queries | `libs/darkbloom-cluster/Sources/DarkbloomClusterStageServing/StageGeometry.swift`, `StageModelGeometry` |
| Segmented activation/state handoff frames | `libs/darkbloom-cluster/Sources/DarkbloomClusterStageServing/StageHandoff.swift`, `StageHandoffEncoder`, `StageHandoffReceiver` |
| Solo/pair prediction, cut choice and crossover | `libs/darkbloom-cluster/Sources/DarkbloomClusterStageServing/StagePlacement.swift`, `StageModelGeometry.predictPair`, `decidePlacement` |
| Two-stage deterministic scheduler model | `libs/darkbloom-cluster/Sources/DarkbloomClusterStageServing/StageScheduler.swift`, `StageScheduleSimulator` |
| Token-commit contract and fault fallback state machine | `libs/darkbloom-cluster/Sources/DarkbloomClusterStageServing/StageFallback.swift`, `StageServingSession` |
| CPU deterministic reference model and staged execution | `libs/darkbloom-cluster/Sources/DarkbloomClusterStageServing/StageReferenceModel.swift`, `StageReferenceSoloModel`/`StageReferenceStagedModel` |
| Receipt generator executable | `libs/darkbloom-cluster/Sources/StageLab/main.swift`, `arch05-stage-lab` |
| Unit tests | `libs/darkbloom-cluster/Tests/DarkbloomClusterStageServingTests/` |
| Proof harness, receipt schema and CLI | `libs/darkbloom-cluster/Sources/DarkbloomClusterStageServingProof/`, `libs/darkbloom-cluster/Sources/StageProofHarness/`, `libs/darkbloom-cluster/Schema/arch05-stage-serving-proof-receipt.schema.json` |

The library uses only Foundation and CryptoKit so it can be typechecked and
tested without the MLX graph or provider dependency graph. The cluster serving
runtime, placement planner and protocol types live in
`libs/darkbloom-cluster`; the MLX SDK supplies model kernels and tensor-parallel
building blocks but no Qwen4 stage runtime. The SDK submodule pin is unchanged.

### Handoff contract

- Frame header is 96 bytes: magic `DBHS`, version, kind, epoch, layer cut,
  stream UUID, sequence, byte offset, total length, payload length and a SHA-256
  digest over the header fields and payload.
- Maximum payload is 16 MiB per frame (matching the existing reference-check
  segment cap); maximum stream total is 1 TiB. The receiver validates stream
  UUID, epoch, cut, monotonic sequence, offset, total length and digest before
  accepting a segment, supports resume at a checked offset, and makes abort
  idempotent.
- A segment that is corrupt, duplicated, reordered, from another epoch/cut, or
  over the declared total is refused. The digest provides integrity only; a
  production adapter must carry frames over the existing authenticated,
  encrypted cluster data plane and must not expose them on an unauthenticated
  socket.

### Fallback contract

`StageServingSession` emits only committed tokens. A failed handoff discards
uncommitted tokens and chooses one of:

- **continueSolo** when solo fallback is enabled, the request fits the solo
  device context, and the committed prefix can be kept or replayed through the
  parent path;
- **failClosed** when the request cannot fit solo or replay is disallowed;
- **parentBehaviour** when the feature switch is off, so the wired path would
  run the parent flow unchanged.

Faults covered by the state machine are handoff stall, corrupt frame, offset or
order mismatch, peer abort, peer loss and deadline expiry. Cancellation and
close are idempotent.

### Proof harness and receipt schema

The unwired `DarkbloomClusterStageServingProof` library and
`arch05-stage-proof-harness` executable run the complete offline proof matrix
and emit a machine-readable JSON receipt conforming to
`libs/darkbloom-cluster/Schema/arch05-stage-serving-proof-receipt.schema.json`
(version `arch05.stage-serving-proof.receipt/v1`). Neither target is imported
by an existing provider, worker or cluster target.

```
swift run --package-path libs/darkbloom-cluster arch05-stage-proof-harness --output receipt.json
swift run --package-path libs/darkbloom-cluster arch05-stage-proof-harness --validate receipt.json
swift run --package-path libs/darkbloom-cluster arch05-stage-proof-harness --require-promotion
```

The receipt carries a version, canonical UTC timestamp, harness identity,
environment (platform, architecture, offline execution mode and declared
hardware lane), optional 40-character source revision, rollback block, summary,
checks, measurements and SHA-256 digests. Every check has a domain, status
(`pass`, `fail`, `unrun`) and an explicit evidence class:

- `executed_local_cpu`: real deterministic arithmetic in this process, covering
  segmented handoff bytes and corruption/reorder/cross-stream refusals, every
  reference-oracle cut (bit-equal logits and greedy tokens), chunked prefill,
  state export/import, committed-prefix solo fallback replay, repeatability and
  all token-commit/fault state-machine paths.
- `modeled`: geometry, capacity unlock, crossover, placement policy and
  stage-aware scheduler arithmetic over the registered model geometry and
  modeled device/link rates. These prove the model's internal consistency, not
  hardware performance.
- `two_mac_hardware`: link probe, GPU token parity across cuts/chunks, GPU state
  export/import parity, 1M-context peak memory, injected hardware handoff faults
  and sustained TTFT/decode contention. The offline harness always emits these
  six checks as `unrun` and executes no GPU, Metal, weights or cross-Mac
  transfer.

The validator rejects a two-Mac hardware check or measurement that claims
`pass`/`fail` without `environment.hardwareLane`, rejects unrun local/modeled
checks, duplicate ids, non-finite measurements, malformed digests and any
rollback regression (`defaultOff` false or an existing target importing the
module), and requires the summary counts/verdicts to equal those recomputed
from the checks. `promotionReady` is true only when every local check passed and
every two-Mac hardware check passed; a local receipt therefore reports
`localProofVerdict: pass`, `hardwareProofVerdict: unrun`, six blocking unrun ids
and `promotionReady: false`. The CLI exits 2 under `--require-promotion` until
that gate is met, and `--validate` exits 1 on any validation error.

Local proof execution (no hardware lane): all 31 local/modeled checks pass; the
six two-Mac hardware checks remain `UNRUN`. Receipt digests bind the executed
reference prefill logits and 12-token fallback trace so a rerun can be compared
byte for byte; the offline harness measurement is wall-clock harness runtime
only, not serving performance.

## Modeled evidence

All timing numbers below are modeled from device-rate and link assumptions by
`arch05-stage-lab`; they are not hardware measurements. Memory and byte counts
are derived from registered model configurations. The CPU exactness oracle is a
reduced synthetic Qwen4-like model (`StageReferenceConfig`: 8 layers, hidden 8,
vocabulary 32, deterministic GDN/attention/MoE arithmetic) that executes real
arithmetic locally; it is not Qwen4-35B-A3B, Gemma 4 26B, or GPU/two-Mac
execution.

- With 32 GiB free beside a co-resident model, Qwen4 solo maximum context is
  449,092 tokens; the pair reaches the 1,048,576-token cap. Concurrent requests
  at 262K context: 1 solo versus 6 paired; at 1M: 0 solo versus 1 paired.
- With equal M5-Ultra-like rates, Qwen4 first-token speedup is 1.555x at 16K
  prompt, 1.722x at 32K, 1.820x at 64K and 1.873x at 128K, with a first-token
  crossover near 4,394 prompt tokens. Gemma 4 reaches 1.98x at 128K with a
  crossover near 518 tokens. Decode stays 0.998x solo at these B=1 rates.
- On a modeled mixed M3-Ultra-like plus M5-Ultra-like pair, Qwen4 at 128K
  prompt and 141 output tokens improves total request time from 17.499 s solo
  to 13.829 s paired, but decode drops from 82.0 to 71.3 tok/s and the decision
  stays solo for shorter prompts where the decode loss outweighs prefill gain.
- Scheduler model for four concurrent 4K/64 lanes on Qwen4: serial lookahead
  aggregate is 60.83 tok/s versus 100.17 tok/s for stage-aware admission and
  prefetch. Single 32K/128 request time improves from 5.572 s to 3.809 s with
  one-chunk lookahead. Scheduling 16K/8 plus 512/64 reduces makespan from
  1.985 s to 1.803 s and cuts the short request's TTFT from 1.215 s to 0.156 s,
  while the long request's TTFT rises from 1.067 s to 1.124 s.
- Qwen4 chunk activation is 64 MiB for a 4,096-token chunk (four 16 MiB
  frames) and the modeled link hop is 8.96 ms; decode-step link cost is 0.026
  ms. A 1M-context state export is 11.71 GiB per rank, 750 frames, with a
  modeled single-hop transfer example of 1.68 s.
- The reduced synthetic CPU oracle passed 14/14 checks: bit-equal logits and
  tokens across seven cut positions, chunked prefill at chunk sizes 1–4, KV and
  recurrent state handoff equality, corrupt-frame refusal, and solo fallback
  reaching solo tokens. This is a synthetic 8-layer/8-hidden/vocab-32
  Qwen4-like oracle, not Qwen4-35B-A3B or Gemma 4 26B GPU parity; real
  hardware and two-Mac exactness remain unrun.

## Compatibility and rollback

- No provider, worker, LaunchAgent, model manifest or runtime file imports the
  `DarkbloomClusterStageServing` or `DarkbloomClusterStageServingProof`
  modules. With the targets absent or unused, all parent paths behave byte for
  byte as at base `5c319f4caa`; rollback is deleting the new sources, schema,
  tests, executable and `Package.swift` entries.
- A future wired adapter must sit behind an explicit default-off model/chip
  switch and a rollback switch that restores the parent path with no new code
  running. Numeric knobs such as layer cut and activation layout must join
  cache/checkpoint identity before state is shared.
- Qwen4 cluster serving remains unapproved; an adapter needs model-type and chip
  qualification, worker switch forwarding and coordinator-visible capability
  changes before any real traffic.
- Keep the existing pair pairing, encryption and owner boundary. Frames carry
  raw activations and state and must stay inside the owner-controlled pair's
  existing secure channel.

## Qualification and .28 canary plan

1. **Offline (done).** `swift test` for the new modules and `arch05-stage-lab`
   plus the `arch05-stage-proof-harness` JSON receipt on a local device. Full
   `libs/darkbloom-cluster` SwiftPM graph build is unrun because the MLX
   submodule/dependency graph is heavy on this shared host.
2. **Two-Mac proof lane (needs T3-HW / BIG-05 hardware lane).** On a cleared
   same-chip TB5 pair, run the six receipt checks currently marked `unrun`:
   measure link latency/bandwidth, frame-hop latency, GPU token exactness
   across cuts and chunks, state export/import exactness, peak memory at 1M
   context and injected handoff faults, then declare the lane in the receipt
   and run `--require-promotion` before any `.28` canary consideration.
3. **Worker adapter, default off.** Add a stage adapter behind a reviewable
   switch for Qwen4 and Gemma 4 only, keeping the parent path intact; verify
   foreground and installed-service switches match; prove solo fallback on peer
   loss and cancellation.
4. **.28 canary.** Enable only on allowlisted owner-controlled pair(s), with a
   small traffic slice of long-context prompts, exact-output sampling against
   solo, and rollback drill (switch off restores parent behavior). Promotion
   requires zero token mismatches, measured memory headroom, passing fault
   matrix and no regression in TTFT or error rate.

## Unrun items

Real GPU execution, cross-Mac transfer, worker/runtime wiring, full provider or
cluster package builds, measured hardware performance and Qwen4 cluster approval
are all unrun. Treat every timing above as a planning model, not a claim.

## Related

- [Two Macs as one provider](../provider/two-mac-cluster.md)
- [Native block-generation adapter](native-block-inference.md)
- [Qwen4-35B-A3B support](../reference/qwen4-35b-a3b-support.md)
- [Hardware and memory safeguards](hardware-support.md)
