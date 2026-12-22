# Provider process

> Last updated: 2026-12-21

The provider is the Apple Silicon Mac that decrypts prompts and runs inference.
It ships as one Swift package (`provider-swift/`) producing the `darkbloom` CLI,
a `darkbloom-enclave` helper and an optional `darkbloom-fan-helper`, all built
on the `ProviderCore` library and the three pinned MLX submodules described in
[`mlx-swift.md`](mlx-swift.md). This page maps the process's components; the
inference path itself is in [`../inference.md`](../inference.md).

## Context

The provider connects outbound to the coordinator over WebSocket, decrypts each
request in-process with its X25519 node key, serves it through one in-process
CBv2 engine per resident model, and encrypts the response back. It is the
decryption endpoint of the hop-by-hop model
([`../security/encryption.md`](../security/encryption.md)), so everything that
touches plaintext — template rendering, tokenisation, the engine, the KV cache —
lives inside this one hardened process. The authoritative provider version is
`ProviderCore.version` in `provider-swift/Sources/ProviderCore/ProviderCore.swift`.

## Mechanism

### Binaries and libraries (`provider-swift/Package.swift`)

| Product | Kind | Role |
|---|---|---|
| `darkbloom` | executable | CLI: `start`, `status`, `doctor`, `logs`, `benchmark`, `models`, `fan`, `watchdog`; long-running serve modes host an `NSApplication(.accessory)` run loop that registers for [legacy APNs](../security/encryption.md#legacy-apns-registration) in process and owns their drain signals (`ProviderAppKitHost.shouldHost`, `provider-swift/Sources/darkbloom/ProviderAppKitHost.swift`) |
| `darkbloom-apns-relay` | executable, not shipped | Would own AppKit and the APNs callbacks outside the serving process; no release stages or launches it ([legacy APNs](../security/encryption.md#legacy-apns-registration)) |
| `darkbloom-enclave` | executable | Secure Enclave helper used by [coordinator/api/install.sh](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/install.sh) before the daemon runs: `attest`, `sign`, `info` (`provider-swift/Sources/darkbloom-enclave-cli/`) |
| `darkbloom-fan-helper` | executable | Opt-in root LaunchDaemon for fan control; never installed by default (`provider-swift/Sources/DarkbloomFanHelper/`) |
| `ProviderCore` | library | Everything below; shared by the CLI and helpers |
| `ProviderCoreFoundation` | library | Pure-Foundation pieces also linked by publish tooling: `WeightHasher`, `PromptContractIdentity`, `TemplateRenderCheck`, `ModelScanner`, `Manifest` (`provider-swift/Sources/ProviderCoreFoundation/`) |
| `DarkbloomFanCore`, `DarkbloomFanProtocol`, `DarkbloomFanService` | libraries | SMC access, XPC boundary and lease validation for the fan helper |

### `ProviderCore` components

| Component | Responsibility | Code |
|---|---|---|
| Coordinator client | WebSocket connection, reconnect policy, protocol codec, registration | `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient.swift`, `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorReconnectPolicy.swift`, `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientCodec.swift` |
| `ProviderLoop` (actor) | Event loop: inference requests and cancellations, `load_model` / `prefetch_model` / `desired_models`, heartbeats and capacity, attestation challenges, startup preload, idle timeout, auto-update | `provider-swift/Sources/ProviderCore/ProviderLoop.swift` and its `ProviderLoop+*.swift` extensions |
| Inference | `MultiModelBatchSchedulerEngine` → one `EngineV2Bridge` per model → CBv2; slot construction, memory model, deadlines, MTP, vision | `provider-swift/Sources/ProviderCore/Inference/` — [`../inference.md`](../inference.md), [`../hardware-support.md`](../hardware-support.md) |
| KV cache tiers | Encrypted SSD attention snapshots and complete checkpoints (`KVCacheSSD/`); resident paged blocks and recurrent checkpoints require explicit memory opt-in. `KVCache/` retains the legacy cache API and the shared key-wrapping service | `provider-swift/Sources/ProviderCore/KVCacheSSD/`, `provider-swift/Sources/ProviderCore/KVCache/` — [`../prefix-cache.md`](../prefix-cache.md) |
| Model discovery and download | Scan of the Hugging Face cache, quantization detection, padded memory estimate, catalog client, prefetch and hot-swap | `provider-swift/Sources/ProviderCore/Models/`, `provider-swift/Sources/ProviderCore/Server/ModelPrefetchCoordinator.swift` |
| Model residency hot-swap | Optional default-off pure planner and deterministic simulator for selection retirement, LRU load admission and single-model swap, plus the gated transactional selection path; [model-hot-swap.md](../model-hot-swap.md) | `provider-swift/Sources/ProviderCore/Inference/Memory/ModelHotSwapPlanner.swift`, `ModelHotSwapSimulation.swift`, `provider-swift/Sources/ProviderCore/ProviderLoop+ModelHotSwap.swift` |
| The local API (Only me or Both, me first) | OpenAI-compatible HTTP on loopback or tailnet (Only me: `start --local`, in `StandaloneServer`; Both, me first: `--me-first`/`--local-endpoint`, in the `ProviderLoop`) using the upstream `MLXLMServer` router over the same engine | `provider-swift/Sources/ProviderCore/Server/StandaloneServer.swift`, `provider-swift/Sources/ProviderCore/Server/LocalInferenceHTTP.swift` |
| Security and identity | Secure Enclave P-256 identity, attestation blob, APNs code-identity, anti-debug, environment scrub, SIP/boot checks | `provider-swift/Sources/ProviderCore/Security/`, `provider-swift/Sources/ProviderCore/Apns/APNsBridge.swift` — [`../security/attestation.md`](../security/attestation.md) |
| Crypto | X25519 node keypair; NaCl Box via `swift-sodium` for the coordinator wire | `provider-swift/Sources/ProviderCore/Crypto/NodeKeyPair.swift` |
| Service management | launchd agents for the provider and the crash-recovery watchdog (`io.darkbloom.watchdog`), env allowlist (`passthroughEnvKeys`), daemon state file, sleep prevention | `provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift`, `provider-swift/Sources/ProviderCore/Service/WatchdogAgent.swift`, `provider-swift/Sources/ProviderCore/Service/DaemonStateFile.swift`, `provider-swift/Sources/ProviderCore/Service/ProcessLifecycle.swift` |
| Pressure and drain signals | Optional `pressure-signals` beta samples thermal, memory and queue pressure into `ProviderPressureSignal`; publishes `pressure_protocol: 1` and `pressure` on `register`/`heartbeat`, extends `provider_drain` with reason/deadline, and sheds new coordinator work early (503 draining + `retry_after_ms`) without cancelling active requests. Off by default; config-backed with optional process env override / rollback | `provider-swift/Sources/ProviderCore/Protocol/ProviderPressureSignal.swift`, `provider-swift/Sources/ProviderCore/ProviderLoop+PressureSignals.swift`, `provider-swift/Sources/ProviderCore/Config/BetaFeatures.swift` |
| Admission/backpressure/cancellation control | Default-on bounded waiting ledger for coordinator requests (`DARKBLOOM_PROVIDER_ADMISSION_CONTROL`, `0`/`false`/`no`/`off` disables): high/low watermarks (24/12 requests, 192/96 MiB under 32-request/256 MiB caps) shed arrivals with retryable 429 `queue_full` + `retry_after_ms`; a 15 s queue timeout refuses a still-waiting request and releases its reservation; cancels settle waiting tickets at once and skip their admission handler; low-cardinality `/metrics`. Off creates no controller and keeps the parent path byte-identical | `provider-swift/Sources/ProviderCore/ProviderAdmissionControl.swift`, `provider-swift/Sources/ProviderCore/ProviderLoop+AdmissionControl.swift` |
| Hardware and telemetry | Chip identity, memory, thermal state; request profiles and telemetry allowlists | `provider-swift/Sources/ProviderCore/Hardware/`, `provider-swift/Sources/ProviderCore/Telemetry/` — [`../telemetry.md`](../telemetry.md) |

```mermaid
flowchart LR
    Coord[coordinator] -- WebSocket, NaCl Box --> CC[CoordinatorClient]
    CC --> PL[ProviderLoop]
    PL --> MM[MultiModelBatchSchedulerEngine]
    LH[StandaloneServer / LocalInferenceHTTP] --> MM
    MM --> B1[EngineV2Bridge model A]
    MM --> B2[EngineV2Bridge model B]
    B1 --> E[CBv2 EngineV2 → Metal]
    B2 --> E
    B1 -. capability and identity gates .-> SSD[Encrypted SSD snapshots / complete checkpoints]
    B1 -. explicit memory opt-in .-> RAM[Resident paged blocks / recurrent checkpoints]
    PL --> SE[Secure Enclave identity / attestation]
```

### Process boundaries

`ProviderLoop+Serve.swift` reads App Attest messages, authorization status,
attestation challenges, coordinator cancels and connection invalidation before
forwarding slower events to its ordered work consumer. An inference handler
awaiting a model load therefore cannot hold a renewal reply, a received grant
update or a challenge answer. Both consumers belong to the same serve
invocation; shutdown finishes the work stream and waits for its consumer. The
[attestation lifecycle](../security/attestation.md#provider-connection-control)
owns the connection and trust guarantees.

A coordinator cancel never waits in the work consumer. Cancelling reaches the
request's engine, and a two-Mac pair's engine can be held for up to 30 s by a
rank reservation (see [the pair engine queue](../inference.md)); a cancel in the
consumer used to hold every later event that long, so challenges timed out and
new requests spent their first-content budget waiting. The reader now holds a
cancel for a request whose admission has not returned and applies it when that
admission returns, exactly where the consumer applied it; any other cancel runs
at once, beside the consumer (`routeCoordinatorCancel` in
`provider-swift/Sources/ProviderCore/ProviderLoop+WorkFIFO.swift`). A cancel
therefore never runs before or during its own request's admission and is never
lost, and it waits for no other request's work.

An accepted request whose model is not resident releases the work consumer when
it starts waiting for the load (`releaseWorkFIFO` in
`provider-swift/Sources/ProviderCore/ProviderLoop+WorkFIFO.swift`), so later
inference requests are not held behind weight loading. A coordinator cancel for
the waiting request is applied when its admission returns, before the events
that wait for it. Connection, drain and
model-management events, and the end of the work stream, still wait for it. So
does a request for another model that is not resident, before its pre-accept
capacity check (`awaitReleasedLoads`): the waiting load may not yet hold the
memory or slot that check sizes. A request for the model being loaded is checked
at once; if the check fails, it waits for that load and is checked again,
because the load already holds the memory the check sized for a second copy.
Native MiMo requests keep the serial consumer.
`DARKBLOOM_TTFT_COLD_LOAD_RELEASE=0` restores the fully serial consumer.

Requests read off the connection hold their ciphertext until their admission
returns. The reader queues at most 64 of them, and 512 MiB of ciphertext, at
once (`CoordinatorQueueBudget`, `queueCoordinatorAdmission` in
`provider-swift/Sources/ProviderCore/ProviderLoop+WorkFIFO.swift`). The
coordinator keeps at most a provider's width pending, so this binds only while
admission is stalled (a serial load) and expired or cancelled requests keep
arriving. A request past it is refused on arrival with `queue_full` on a
capacity 429, as the engine's own queue refuses, its service reservation
released, and is never queued. Unlike a `draining` refusal, the coordinator
spends a capacity retry on it and counts it against this Mac's capacity for
the model. The reader never waits for room, so cancels, challenges and trust
updates keep flowing.

With `DARKBLOOM_PROVIDER_ADMISSION_CONTROL` (default on; `0`/`false`/`no`/`off` disables), arrivals also pass
through `ProviderAdmissionController` (`ProviderAdmissionControl.swift`,
`ProviderLoop+AdmissionControl.swift`): a bounded waiting ledger with 24/12
request and 192/96 MiB high/low hysteresis watermarks under 32-request/256 MiB
caps sheds new work on arrival with retryable capacity 429 `queue_full` +
`retry_after_ms`; a request still waiting for its FIFO turn after 15 s is
refused with the same 429 and releases its service reservation; a coordinator
cancel settles a waiting ticket immediately (freeing its controller capacity)
and skips its admission handler at its turn; the connection reader's
`.disconnected` event settles all still-waiting tickets the same way before
their queued FIFO turns run. The parent `CoordinatorQueueBudget` ciphertext
charge remains held until a settled ticket's FIFO turn returns. Off creates no
controller, so the parent path, cancellation timing and `/metrics` body are
byte-for-byte unchanged.

- **In-process inference.** The MLX stack is linked into the `darkbloom`
  binary; there is no Python interpreter and no inference subprocess. Runtime verification can launch a child for paged-kernel preflight
  (`PagedKernelPreflight`, `runtime-smoke`); platform checks and service
  management also invoke system tools. The crash-recovery watchdog is
  managed separately by launchd. The optional local HTTP
  endpoint serves from the same loaded models in the same process.
- **Fan helper.** A separate root LaunchDaemon that accepts an activity lease
  only from the exact Darkbloom signing identity and can write only the SMC fan
  keys exposed by `DarkbloomFanCore`; it receives no prompts, keys or network
  (`provider-swift/Sources/DarkbloomFanProtocol/FanIPC.swift`,
  `provider-swift/Sources/DarkbloomFanHelper/FanXPCService.swift`).
- **promptsidecar** is a coordinator-side process; the provider computes the
  same contract identity locally and never talks to it
  ([../prompt-contract-sidecar.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/prompt-contract-sidecar.md)).

### Reconnect and attestation lifecycle

`ProviderLoop.run` captures the existing process key for `CoordinatorClient`'s
endpoint-resumption responder. `CoordinatorClient.connectAndRun` gives every
socket a fresh registration nonce and clears its resume state on teardown.
The normal provider installs
the [protocol-1 resumption responder](../../reference/protocol-messages.md#app-attest-endpoint-resumption-candidate)
without requiring the worker flag. It is synchronous, with no Apple operation,
model-state change or key persistence. It proves custody only; the platform decides
whether the new connection may serve. Unexpected disconnect still cancels that
connection's inference requests, except the ones a coordinator marked
resumable ([request resume v1](../../reference/protocol-messages.md#request-resume-v1)):
those keep running for up to 15 s, and a matching dispatch from a surviving
coordinator, on the new connection, takes their whole answer. Endpoint
resumption itself does not resume interrupted completions or prove two-minute
engine continuity.

A link can die with no TCP reset and no close frame, for example when the
coordinator node is hard-reset. `sessionLoop` pings every `pingInterval` (2 s)
and declares the link dead when no frame comes in for more than `deadAfter`
(20 s; `CoordinatorLinkLiveness`). Every inbound frame counts, not only a pong,
so a busy stream whose pongs are late keeps its link. The bound outlasts the
coordinator edge's own write budget for the largest request body (at least 5 s,
`size / 2 MiB/s` above that: about 10.5 s for 21 MiB), so pongs queued behind a
large body never end the link. The connection is read on its own queue by
`CoordinatorFrameReader`
(`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorFrameReader.swift`),
which arms the next read inside the callback of the one before and hands
messages to the session in order. Handling a message waits on the
`CoordinatorClient` actor; in 0.10.13 to 0.10.19 the next read waited for
that handling, so a handling longer than those versions' 6 s bound, a large
vision request among others, left pongs and frames unread and the provider
dropped a live link 6 to 8 s after the request came in. When
the provider drops a link it judged dead it first sends a close frame with the
private code 4001 (4002 after a suspension; `CoordinatorLinkCloseCode`), so the
coordinator records `ws_close_4001` instead of a frame-less read error; on a
link that is really dead the frame is lost. Because every frame read counts
as liveness, a handler that stops would otherwise hide behind the frames
still arriving while they pile up in memory. `CoordinatorFrameBacklog`
(`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorFrameBacklog.swift`)
counts the frames read and not yet handled, the one being handled included;
past 768 MiB, 4,096 frames, or an oldest frame 20 s old
(`CoordinatorInboundBacklog`), the reader stops reading and the ping task
closes the link with the private code 4003 (`ws_close_4003`). No frame is
dropped: the coordinator settles the requests of the closed link. The ping task reads the
continuous clock: a tick that is `suspensionGap` late (the Mac slept) reconnects
once, and a shorter late tick restarts the silence window instead of counting
as missed pongs. Before the coordinator's first frame on a new connection the
bound is `firstFrameGrace` instead of `deadAfter`: the coordinator answers a
connection, and its pings, once it has registered the provider, which takes
longer when many providers reconnect at once.

When a connection attempt fails or a session ends with an error,
`CoordinatorClient.runLoop` waits before the next attempt.
`CoordinatorReconnectPolicy` chooses the range of that wait from how the last
attempt ended, and `runLoop` draws the wait at random from that range.
`CoordinatorSessionRecorder` records how long the session stayed open after its
`register` frame. It also records the code of a close frame from the coordinator
side. A session that stayed open for `stableSessionDuration` or more resets the
backoff. A drop after a long session then does not pay the waits that earlier
drops grew. A close frame with code `1012` and the reason `planned move` gives
`plannedCloseRange`, no wait, and the backoff does not grow: only the
coordinator's close pacer sends it, at a bounded rate, the members of a pair
first, so the provider reconnects at once. Any other close frame with code
`1001` (going away) or `1012` (service
restart) gives `fleetCloseDelayRange`, and the backoff does not grow: the server
side sends these codes to every provider at once, for example when a proxy
reloads or a coordinator stops, and the spread keeps the reconnects of a fleet
of up to about 1,400 providers below a coordinator that registers 95 per second;
a larger fleet also relies on `firstFrameGrace` while it waits for its answer.
Any other end of a
stable session gives `stableSessionRetryRange`, so a dead link reconnects at
once, and the backoff does not grow. Every other end takes the next
`ExponentialBackoff` range and grows the backoff. The receive callback
records the close code on the connection queue, because the transport state
change that follows the frame can end the session first. Network.framework
reports a code that it does not name, such as `1012`, as `noStatusReceived`;
the callback then reads the code from the first two bytes of the frame's
payload (`sentCloseCode`) and the reason from the bytes after them
(`sentCloseReason`). The
[close codes](../../reference/protocol-messages.md#close-codes-and-the-reconnect-wait)
and the [runtime constants](../../provider/cli-reference.md#runtime-constants)
give the codes and the values. Sources:
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorReconnectPolicy.swift`
(`CoordinatorReconnectPolicy`),
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorLinkLiveness.swift`
(`CoordinatorLinkLiveness`, `CoordinatorLinkWatch`),
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClientState.swift`
(`CoordinatorSessionRecorder`, `LinkActivityTracker`) and
`provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+Connection.swift`
(`runLoop`, `sessionLoop`, `receiveLoop`, `sentCloseCode`).

Apple exchanges use `AppAttestShadowReply`, a capability bound to their original
`NWConnection`, rather than the reconnectable outbound router. Late results are
discarded after transport replacement, even before `ProviderLoop` consumes the
disconnect event. Sources: `provider-swift/Sources/ProviderCore/Coordinator/CoordinatorClient+Connection.swift`
(`connectAndRun`), `Coordinator/AppAttestShadowReply.swift` (`sendAppAttestShadow`)
and `provider-swift/Sources/ProviderCore/ProviderLoop+Serve.swift` (`run`).

The default App Attest implementation stays in-process. The internal,
default-off [worker candidate](../security/identity-binding.md#supervised-app-attest-worker-candidate)
uses another invocation of the same signed executable, with no inference or
endpoint private key in the child. `cancelAppAttestShadow` invalidates the old
exchange generation and chains worker retirement before the next transport can
start verification. `stopAppAttestWorkerAndWait` is a terminal shutdown barrier.
The separate `stopAppAttestWorkerForUpdateAndWait` guards installation and every
update restart, including an already-installed candidate. Both also wait, at most
`AppAttestShadowClient.outstandingAttestationWaitSeconds`, for an in-process
attestation already handed to Apple, so its answer is persisted before the process
ends (`AppAttestShadowClient.waitForOutstandingAttestation`). A failed reap withholds
drain completion or postpones update; a fresh `prepare` may retry retained-owner
cleanup only after a failed update returns to idle, never after terminal shutdown.
No worker-stall recovery restarts inference or falls back to in-process Apple
work (`provider-swift/Sources/ProviderCore/ProviderLoop+AppAttestShadow.swift`,
`ProviderLoop+Lifecycle.swift`, `ProviderLoop+AutoUpdate.swift`).

## Invariants

1. Prompts are decrypted only inside this process and never logged; logs carry
   request ids, model ids and token counts — `ProviderLoop+InboundDecode.swift`,
   `ProviderLoop+InferenceHandler.swift`.
2. The X25519 private key is generated in the parent and remains only in that
   process's memory, including with the worker candidate selected; it is never
   exported to the worker or persisted — `Crypto/NodeKeyPair.swift`,
   `ProviderLoop+AppAttestWorker.swift`.
3. The SE P-256 identity binds the node key, binary hash, SIP and boot state
   into every attestation — `Security/AttestationBuilder.swift`,
   `Security/PersistentEnclaveKey.swift`.
4. Installed daemons receive only allowlisted environment variables —
   `Service/LaunchAgent.swift` (`passthroughEnvKeys`).
5. One `EngineV2Bridge` per resident model, at most `max_model_slots` (default
   `3`) — `ProviderLoop+ModelLoading.swift`, `Config/ProviderConfig.swift`.

## Failure modes

| Symptom | Cause | Where |
|---|---|---|
| Daemon exits at start | Metal or RAM preflight failed ([`../hardware-support.md`](../hardware-support.md)) | `provider-swift/Sources/darkbloom/Start/StartCommand+Preflight.swift` |
| Provider offline after a crash | Watchdog agent stopped or persistently disabled | `Service/WatchdogAgent.swift` |
| Env knob has no effect on the installed daemon | Not in `passthroughEnvKeys` | `Service/LaunchAgent.swift` |
| Attestation trust downgraded | SIP off, boot-security warning, or stale APNs code-identity | `Security/BootSecurity.swift`, `Apns/APNsBridge.swift` — [`../../provider/attestation.md`](../../provider/attestation.md) |

## Code map

| Concern | Path |
|---|---|
| CLI | `provider-swift/Sources/darkbloom/` |
| Enclave helper | `provider-swift/Sources/darkbloom-enclave-cli/` |
| Core library | `provider-swift/Sources/ProviderCore/` |
| Foundation-only library | `provider-swift/Sources/ProviderCoreFoundation/` |
| Fan control | `provider-swift/Sources/DarkbloomFanCore/`, `provider-swift/Sources/DarkbloomFanProtocol/`, `provider-swift/Sources/DarkbloomFanService/`, `provider-swift/Sources/DarkbloomFanHelper/` |
| Cache setup and outcomes | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+AttentionPrefixCache.swift`, `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2RequestUsageSignal.swift` |
| Download publication and catalog bounds | `provider-swift/Sources/ProviderCore/Models/ModelDownloader+Manifest.swift`, `provider-swift/Sources/ProviderCore/Models/ModelCatalogClient+Bounds.swift` |
| Shared system command execution | `provider-swift/Sources/ProviderCore/Process/SecurityCommandRunner.swift`; doctor probes retain deadlines through `provider-swift/Sources/ProviderCore/Process/BoundedProcess.swift` |
| CLI config mutations | `provider-swift/Sources/darkbloom/ConfigMutation.swift` (`withMutableConfig`) |
| Tests | `provider-swift/Tests/` |

## Related

- [`mlx-swift.md`](mlx-swift.md) — the three pinned submodules and the metallib
- [`../inference.md`](../inference.md), [`../prefix-cache.md`](../prefix-cache.md), [`../hardware-support.md`](../hardware-support.md)
- [`../security/encryption.md`](../security/encryption.md), [`../../provider/attestation.md`](../../provider/attestation.md)
- [coordinator.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/components/coordinator.md) — the other side of the WebSocket
- [`../../provider/cli-reference.md`](../../provider/cli-reference.md), [`../../provider/fan-control.md`](../../provider/fan-control.md)
