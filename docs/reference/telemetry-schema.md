# Telemetry event schema

> Last updated: 2026-12-16

The shape of a telemetry *event* as it exists in three mirrors (Go, Swift,
TypeScript), the closed enums it carries, and the tests that keep the mirrors
identical. Only one producer of this shape is live today: the coordinator's own
emitter, which forwards to Datadog. The coordinator has no client ingestion
route; the retired `POST /v1/telemetry/events` is not registered and gets a
plain 404. What each live datum is and where it goes:
[telemetry-inventory.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/telemetry-inventory.md); design and failure modes:
[`../architecture/telemetry.md`](../architecture/telemetry.md).

The Swift implementation and its fixture checks are local to this repository.
Go and TypeScript references below identify external platform contracts; local
checks do not execute those implementations or certify their current live
compatibility. Coordinate changes and record private qualification
separately, without introducing a backend build into the public provider suite.

The terminal-profile [prediction decision fields](prediction-decision-telemetry.md)
(since 0.10.25 including `prefill_rate_source` and its floor values) use the separate Go/Swift profiler protocol, not this event shape or its
TypeScript mirror. Their optional `unbounded_reason` is a closed engine cause
folded by the coordinator before storage; it adds no event fields. So do the
profile's optional tool-call counts, `tool_calls` and
`tool_calls_breaking_declaration` ([profile counts](protocol-messages.md)):
counts only, absent when a response returned no call, and ignored by a
coordinator that does not read them.
So does the profile's optional `answer_prefill_applied`: `true` when the
request answered at once (its prompt ended with an open answer message,
[`answer_prefill`](protocol-messages.md#inference_request)), absent otherwise.
Its optional `answer_prefill_tools_applied` is `true` when such a request also
had tools in its prompt with `tool_choice` `auto`, absent otherwise.
Its optional `answer_prefill_forced_call_applied` is `true` when a thinking-off
request with a forced call had its prompt end with an empty, closed thought,
absent otherwise. Its optional `reasoning_declined` is `true` when an Inkling 2
request declined its reasoning (`reasoning.exclude` true or `include_reasoning`
false), whether or not it was then served as thinking off, absent otherwise.

Durable cache statistics use optional typed heartbeat objects, not event
`fields`: [`slots[].prefix_cache`](protocol-messages.md#slotsprefix_cache) and
`backend_capacity.prefix_cache_maintenance`. The live producer/consumer and
counter units are listed in the [telemetry inventory](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/telemetry-inventory.md).
The client event facade remains disabled.

Cache donation outcomes also use the separate typed heartbeat protocol:
[`PrefixCacheDonationOutcomeCount`](protocol-messages.md) carries a bounded
reason and a cumulative count. Complete-checkpoint providers distinguish host
memory refusal, epoch invalidation, maintenance contention, insufficient disk
space, unsafe roots, write I/O failure, unreadable existing files and eviction.
`skipped_novel` identifies a complete checkpoint declined before any write
budget was charged because neither the coordinator's
`cache_repeated_prefix_tokens` nor local tag history showed repeat demand.
`write_priority_limited` identifies exhaustion of the novel-checkpoint write
share; `write_rate_limited` identifies exhaustion of the total write budget.
See the [SSD write policy](ssd-kv-cache.md#size-and-eviction-rules) for admission
semantics (`SSDWriteRateLimiter.decision`).
The legacy `write_failed` remains the fallback for unclassified producer errors
and older providers; it is not an I/O-error total. These are not event `fields`
and do not add fields to the TypeScript event mirror.

Paged allocator observations use the separate optional
[`slots[].paged_storage`](protocol-messages.md#slotspaged_storage) heartbeat
object ([coordinator/protocol/paged_storage_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/paged_storage_telemetry.go), `PagedStorageTelemetry`).
They add no event fields. The native queue captures
`PagedKVStorageSnapshot`; `PagedStorageTelemetryAdapter` copies its scalars and
computes age for the heartbeat without traversing allocator ownership. Optional
`allocator_padding_bytes` and `last_allocation_allowance_bytes` distinguish
retained nonusable bytes from released preparation allowance. The canonical
[paged_footprint_wire.json](../../provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/paged_footprint_wire.json) fixture pins their
wire representation and omission behavior across Swift, Go and TypeScript.

Process ownership uses optional
[`backend_capacity.telemetry.process_memory`](protocol-messages.md#backend_capacitytelemetryprocess_memory)
([coordinator/protocol/process_memory_telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/process_memory_telemetry.go), `ProcessMemoryTelemetry`).
The Swift producer, Go consumer and TypeScript mirror share the canonical
[process_memory_wire.json](../../provider-swift/Tests/ProviderCoreTests/Fixtures/Protocol/process_memory_wire.json) fixture. These scalar
observations add no event fields.

Autopilot busy and stall diagnostics use the optional
[`model_autopilot` state](protocol-messages.md#model_autopilot-state) on
registration, every heartbeat and each `model_autopilot_status`:
`busy_reasons`, `busy_reason`, `busy_since_ms` and `transition_stalls`. The
provider (`ProviderLoop.publishModelAutopilotSnapshot`) reports them only with
saved Autopilot consent, rebuilt for every heartbeat and on each capacity tick
(`superviseTransitions`). Their closed vocabularies are listed with the state.
They add no event fields or kinds.

## Autopilot tick diagnostics

[coordinator/registry/autopilot_control.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/autopilot_control.go) (`newAutopilotControl`) writes the
structured `model autopilot tick` process log. Its aggregate `live_cohort`,
`live_active`, `shadow`, `live_proposed` and `shadow_proposed` fields follow the
[admin summary contract](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/api-contracts.md#experimental-model-autopilot).
`observe_only` remains the global switch; it does not label every machine in a
mixed rollout. These are coordinator process-log attributes, not new fields or
kinds in `TelemetryEvent`, and contain no machine/account identifiers.

## Local provider drain events

`provider-swift/Sources/ProviderCore/Service/ProviderDrainTelemetry.swift`
(`ProviderDrainTelemetry`) writes a local stderr JSON event when phase or
remaining-work count changes. It contains only `operation = provider_drain`,
`reason` (`serving`, `draining`, `drained`, `timedOut`, `forced`, `busy`),
`in_flight`, and `coordinator_acknowledged`. It has no inference/control IDs,
models, credentials, prompts or responses. These local records are not uploaded;
the privacy-disabled `TelemetryClient` and the wire enums remain unchanged. A process with no registered coordinator session (during
startup, while idle outside its schedule, or while reconnecting) can be drained without claiming `coordinator_acknowledged = true`. The daemon state and CLI also report the drain deadline and outcome.

## Local batched provider diagnostics

`DARKBLOOM_PROVIDER_TELEMETRY_BATCH` (default on; `0`/`false`/`no`/`off` disables) wires `TelemetryClient` into
`provider-swift/Sources/ProviderCore/Telemetry/ProviderTelemetryBatch.swift`,
which projects the closed operational diagnostic kinds onto a fixed label
allowlist and writes aggregated, bounded NDJSON batch lines to the owner-only
local file `~/.darkbloom/provider-telemetry.jsonl`. The file is a local
diagnostic aid, not a `TelemetryEvent` wire mirror: it has its own `schema: 1`
line (`version`, `window_start`, `window_end`, `events`, `overflowed`,
`buckets[]`), never carries `message`, `stack`, `request_id`, `machine_id`,
`account_id`, prompts or completions, is never uploaded, and adds no coordinator
protocol fields or kinds. With the switch off the client remains inert. The
same switch applies the change-only `ProviderTelemetryDaemonStateGate` to the
provider loop's daemon-state snapshot writes (see
[telemetry architecture](../architecture/telemetry.md#default-off-batched-diagnostics-and-daemon-state-writes)
and [configuration](../reference/configuration.md)).


## Mirrors

Serving-rate observations are heartbeat capacity fields, not events in this
schema. Their optional age/count/epoch and workload-bucket contract is documented
in [protocol messages](protocol-messages.md#slotsperformance_measurements) and mirrored by the
Go/Swift profiler fixture. They do not add an event kind or a TS event field.

| Mirror | File | Types | Role today |
|---|---|---|---|
| Go (canon) | [coordinator/protocol/telemetry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/telemetry.go) | `TelemetryEvent`, `TelemetrySource`, `TelemetrySeverity`, `TelemetryKind` | shape and enums |
| Go emitter | [coordinator/telemetry/emitter.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/telemetry/emitter.go) | `Emitter.Emit`, `Event` | the only live producer; source forced to `coordinator`; Datadog is the sole durable sink |
| Swift | `provider-swift/Sources/ProviderCore/Telemetry/TelemetryEvent.swift` | `TelemetryEvent`, `TelemetrySource`, `TelemetrySeverity`, `TelemetryKind` | inert: `TelemetryClient.swift` is a no-op facade (`emit` discards, `configure`/`shutdown` do nothing) |
| TypeScript | [console-ui/src/lib/telemetry-types.ts](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/console-ui/src/lib/telemetry-types.ts) | `TelemetryEvent`, `TelemetrySource`, `TelemetrySeverity`, `TelemetryKind` | types for the platform console's no-op [console-ui/src/lib/telemetry.ts](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/console-ui/src/lib/telemetry.ts) facade |

## Event fields

| JSON key | Go | Swift | TS | Presence | Notes |
|---|---|---|---|---|---|
| `id` | `string` | `String` | `string` | req | UUIDv4 minted by the producer |
| `timestamp` | `time.Time` (RFC 3339) | `String` (ISO 8601) | `string` | req | producer wall clock |
| `source` | `TelemetrySource` | `TelemetrySource` | union | req | see enums; the emitter writes `coordinator` |
| `severity` | `TelemetrySeverity` | `TelemetrySeverity` | union | req | see enums |
| `kind` | `TelemetryKind` | `TelemetryKind` | union | req | see enums |
| `version` | `string` | `String?` | `string?` | opt | component version |
| `machine_id` | `string` | `String?` | `string?` | opt | stable per-machine identifier |
| `account_id` | `string` | `String?` | `string?` | opt | account the event concerns |
| `request_id` | `string` | `String?` | `string?` | opt | correlation with an inference job |
| `session_id` | `string` | `String?` | `string?` | opt | per-process UUID (`TelemetrySession.id` in Swift, `telemetry.SessionID` in Go) |
| `message` | `string` | `String` | `string` | req | developer-authored |
| `fields` | `map[string]any` | `[String: AnyCodableValue]?` | `Record<string, unknown>?` | opt | structured operational fields fixed by the emitting call site |
| `stack` | `string` | `String?` | `string?` | opt | backtrace (panics) |

Casing and omission rules: every key is snake_case and identical across the
three mirrors (`TelemetrySymmetryTests.swift` pins the exact encoded string).
Go optional fields are `omitempty`; Swift uses `encodeIfPresent`; TS marks them
`?`. The six required keys are always present in every mirror. There is no
batch wire type: nothing sends or accepts events.

## Enums

Every raw value is lowercase snake_case. Swift cases are camelCase with an
explicit raw value where the two differ; TS uses string-literal unions.

| Enum | Values |
|---|---|
| `source` | `coordinator`, `provider`, `app`, `console`, `bridge`; the coordinator emitter writes `coordinator` |
| `severity` | `debug`, `info`, `warn`, `error`, `fatal` |
| `kind` | `panic`, `http_error`, `protocol_error`, `backend_crash`, `attestation_failure`, `inference_error`, `runtime_mismatch`, `connectivity`, `oom`, `engine_health`, `log`, `custom` |

The emitter maps severity to `slog` level: `fatal`/`error` → `Error`, `warn` →
`Warn`, `debug` → `Debug`, else `Info`.

## Event fields are fixed at the call site

No server-side field allowlist exists: nothing ingests client events, and the
coordinator emitter does not filter. Each emitting call site passes a fixed set
of operational keys (bounded enums, counters, byte counts and durations; never
prompt, completion, media or cache content), enumerated in
[telemetry-inventory.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/telemetry-inventory.md#coordinator-emitted-events).
No mirror carries a field filter. To add a field, add it at the call site with a bounded value and
list it in the inventory.

### Provider KV backend and precision selection

`EngineV2Factory.makeBridge` constructs an INFO `engine_health` event with
`operation = engine_v2_kv_backend` after a successful build. Its fixed
`fields` keys separate the inference engine, storage backend and resolved live
attention-cache precision. This is a producer-side contract: an injected sink
can observe it, while the production `TelemetryClient` discards it and the
coordinator has no client event ingestion route.

| Key in `fields` | Values | Presence and meaning | Code |
|---|---|---|---|
| `backend` | `engine_v2` | Present on this operation; identifies the inference engine. | `provider-swift/Sources/ProviderCore/Telemetry/EngineHealthEvent.swift`, `EngineHealthEvent.make` |
| `kv_backend` | `paged`, `contiguous` | Present on this operation; the resolved live storage backend, not the checkpoint layout. | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Config.swift`, `emitKVBackendTelemetry` |
| `kv_quantization` | `balanced`, `k8v4`, `k8v8`, `native` | Present on every event constructed by the current `emitKVBackendTelemetry`; the resolved live profile from `ProductionBuild.kvQuantization`, not the raw request, checkpoint profile or weight quantization. Default `native` keeps the owners' original dtypes on the resolved backend. Explicit `balanced` selects K4/V4 history, `k8v4` K8/V4 and `k8v8` K8/V8, all requiring paged execution. Native recent/pending bands and exempt owners remain native under packed profiles. | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Config.swift`, `emitKVBackendTelemetry`; `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVQuantizationPolicy.swift`, `EngineV2KVQuantizationSelection` |

`EngineV2KVQuantizationPolicy.resolve` applies the environment, exact model
override and global selection in that order, and normalizes aliases to these
four values. Exact `mimo_v2` resolves `native` before any override is parsed.
The key is optional across the generic event envelope: older records and
other operations, including `engine_v2_refusal` and `engine_v2_slot_posture`,
can omit it; absence does not mean `native`. Direct Diffusion bridge assembly
does not call this emitter, so the operation is not a complete slot inventory
(`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/DiffusionGemmaProviderBridge.swift`,
`DiffusionGemmaProviderBridge.make`). No new top-level wire enum or heartbeat
field is implied: Go, Swift and TypeScript retain their generic optional
`fields` maps, and doctor reads storage posture rather than this precision key.
The new local `DaemonState.SlotPosture` precision/layout observations are
separate from this event; they do not imply checkpoint fields in telemetry or
the coordinator protocol.

### Provider slot posture acceptance

`EngineV2Bridge.emitSlotPostureTelemetry` constructs this fixed operational key
for `operation = engine_v2_slot_posture`. The provider's `TelemetryClient`
facade discards the event; the coordinator has no client ingestion route. This
is a producer-side field contract, not a live coordinator-emitted datum or a
field allowlist.

| Key | Values | Presence and meaning | Code |
|---|---|---|---|
| `mtp_acceptance` | `exact`, `typical` | Present when `ProviderMTPStatusSnapshot.acceptance` supplies the installed rule; otherwise omitted. Distinguishes the rule from `mtp_acceptance_rate`: typical deliberately keeps more drafts, so a higher ratio alone is not a better-drafter claim. | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+MTP.swift`, `emitSlotPostureTelemetry` |

### Provider early terminal

With `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION`, the event pump
times each request that asked to be answered before its complete-checkpoint
publication, from its terminal to its retirement (that publication, then the
rows' release). One that retires at least 1 ms after its answer
(`retirementAfterTerminalMarkFloor`) gets an INFO `engine_health` event with
`operation = ssd_terminal_before_publication`, its `request_id`, and one
provider-log line (`darkbloom.EarlyTerminal`: `Early terminal: request … retired
N ms after its answer`). The floor is a timing heuristic, not the engine's
decision: a request with nothing to publish retires before its terminal and
normally stays below it, but on a busy bridge the pump's resume after that
retirement can take longer than 1 ms, so such a request can be marked too, and
its line still says its checkpoint publication settled. The `TelemetryClient`
facade discards the event, so the mark exists only in the provider log, joined
with the request's `inference_complete` profile by request ID. Fleet-wide data
has neither: an A/B of the flag must read provider logs, or add a telemetry
field first.

| Key | Values | Presence and meaning | Code |
|---|---|---|---|
| `retired_after_terminal_ms` | integer ≥ 1 | Present on this operation: milliseconds from the client's terminal to the request's retirement, as the pump observed it. For a request that published a complete checkpoint, how long that publication held its rows, KV reservation and service allowance after the answer; for one that published nothing, the pump's own delay. | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+PrefixCacheTelemetry.swift`, `noteRetirementAfterTerminal` |

While such requests wait for retirement the bridge counts them. On each
heartbeat capacity read (`EngineV2Bridge.backendSlotCapacity`) it checks the
oldest one's age against `answeredUnretiredWarnAfter` (`.seconds(60)`), and it
reports only changes:

- when the oldest reaches the bound: a WARN `engine_health` event with
  `operation = ssd_answered_unretired` and a provider-log warning
  (`darkbloom.EarlyTerminal`: `Early terminal: N answered request(s) (model) not
  retired; the oldest was answered M ms ago …`);
- when none is past it again: an INFO event,
  `operation = ssd_answered_unretired_recovered`, and an info line.

A write that never settles therefore shows in the provider log instead of
holding capacity silently. As above, the facade discards the events.

| Key | Values | Presence and meaning | Code |
|---|---|---|---|
| `answered_unretired` | integer ≥ 0 | Present on both operations: requests answered before their publication that have not retired, at that read | `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+PrefixCacheTelemetry.swift`, `emitAnsweredUnretiredTransitionIfNeeded` |
| `oldest_answered_unretired_ms` | integer ≥ 0 | Present on both operations: milliseconds since the oldest of them was answered; `0` when there is none | same |

## External Emitter

The [platform emitter and sinks](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/telemetry.md)
are maintained outside this repository. Provider fixed-vector and Swift symmetry
tests do not execute them or establish their live retention/configuration.

## Tests that pin the mirrors

| Test | File | Pins |
|---|---|---|
| `TestTelemetryJSONSymmetry`, `TestTelemetryKindsMatch` | [coordinator/tests/protocol/telemetry_symmetry_test.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/tests/protocol/telemetry_symmetry_test.go) | canonical event encodes to the exact JSON string; the kind set |
| `telemetryEventJSONSymmetry`, `telemetryKindsMatch`, `sourceAndSeverityRawValues` | `provider-swift/Tests/ProviderCoreTests/Telemetry/TelemetrySymmetryTests.swift` | the Swift mirror of the two Go tests plus the source/severity raw values |
| `TestTelemetryE2E_NoClientIngestionRoute` | [coordinator/tests/api/operations/contracts/telemetry_e2e_test.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/tests/api/operations/contracts/telemetry_e2e_test.go) | the retired ingest route is gone: 404, body not reflected, nothing counted |
| `TelemetryClientTests.swift`, `TelemetryOverflowQueueTests.swift` | `provider-swift/Tests/ProviderCoreTests/Telemetry/TelemetryClientTests.swift`, `provider-swift/Tests/ProviderCoreTests/Telemetry/TelemetryOverflowQueueTests.swift` | the client facade stays inert and the legacy queue purge removes only regular files |

## Related

- [telemetry-inventory.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/telemetry-inventory.md) — every datum, producer, sink, cadence, retention
- [`../architecture/telemetry.md`](../architecture/telemetry.md) — mechanism, invariants, failure modes, Datadog metric names
- [`protocol-messages.md`](protocol-messages.md) — the heartbeat fields the coordinator turns into metrics
