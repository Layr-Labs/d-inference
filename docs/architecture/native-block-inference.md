# Native block-generation adapter

> Last updated: 2026-12-22

This page explains the native block engine and its provider bridge boundary.
DiffusionGemma uses explicit native-container ownership through ordinary slot
loading. Text and prepared image/video-frame requests use the shared HTTP
pipeline; unimplemented generation controls are rejected rather than discarded.

## Context

The shared bridge resolves `ServingRoute` at submission. A coordinator
first-content deadline takes precedence over an inherited owner wait. A local
owner continuation keeps the owner's limits but skips a second queue wait.
Token ID validation and signed blind prompt and output bounds also apply
when a route supplies a default output budget.

Model slot admission and selection transitions are described in
[the model load/unload/hot-swap architecture](model-hot-swap.md). That
default-off planner changes no block-generation dispatch, numerics or resident
block-session lifetime.

Diffusion generation refines a whole canvas before committing output. An
autoregressive iterator cannot represent that state transition: provisional
tokens must not reach text streams, tool parsers, usage or prefix consumers.
The SDK provides a separate native model context and block session while
retaining the provider's existing engine event protocol.

## Mechanism

```mermaid
flowchart LR
    R[Validated request] --> A[Native reservation and admission]
    A --> P[Encoder prefill quantum]
    P --> D[Denoising quantum]
    D --> D
    D --> C[Finalized block]
    C --> T[Block text decoder and stop holdback]
    T --> B[EngineV2Bridge]
    C --> E[Encode complete nonterminal block]
    E --> D
```

`CBv2NativeBlockEngine` runs independent request sessions on one execution queue,
using the existing bounded pull-stream and provider event shapes. Round-robin
admission supports overlapping independent sessions but is not rectangular GPU
batching; each quantum advances one session. Model-specific validation rejects controls that do not yet have a native
implementation instead of ignoring them.

## Invariants

1. Only finalized blocks become output events. The native session owns its
   encoder cache, noise and self-conditioning; cancellation cannot expose a
   provisional canvas. Enforced by
   `libs/mlx-swift-lm/Libraries/MLXVLM/DiffusionGemmaGenerationSession.swift`
   (`advance`) and
   `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/NativeBlockEngine.swift`
   (`consume`).
2. The shared process ledger uses the engine's own exact request estimator,
   preserving full/windowed allocation and auxiliary-state charges rather than
   substituting another architecture formula. Enforced by
   `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2Bridge+Submission.swift`
   (`submitTokenized`) and `EngineV2Bridge+Admission.swift`
   (`reserveSharedRequestBytes`). Existing global memory safeguards remain intact.
3. Complete blocks are decoded together; trailing whitespace/incomplete UTF-8
   is held until stable. A rewrite of already published bytes is an error, not
   a string repair. Enforced by
   `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/NativeBlockTextDecoder.swift`
   (`append`). Stop strings retain the existing `StopHoldback` contract.
   For explicit caller stops, stable text still streams while original token
   IDs wait for terminal reconciliation. This prevents a held suffix from
   requiring retraction of already published IDs. Usage ends at the original
   token completing the delimiter, not the rest of its canvas; tokens are
   never reconstructed by re-encoding displayed text. No-stop token delivery
   and native sampling/state advancement are unchanged.
4. Block throughput includes first-block generation work, using the native
   prompt-complete-to-finish interval. Prefill uses its own engine interval,
   not time to first block. Enforced by
   `provider-swift/Sources/ProviderCore/Inference/Engine/Bridge/EngineV2NativeBlockTiming.swift`
   (`generationRate`, `prefillSeconds`). Ordinary AR/MTP accounting is unchanged.

## Failure modes and capability boundaries

`EngineV2SupportedModels` admits the exact `diffusion_gemma` family for native
execution. `EngineV2VisionPrefill.prepareDiffusion` uses the existing inline-media
ingest/caps, scoped MLX error handling and per-frame tower allocation gate. The
processor preserves input order and expands actual resized-grid token counts.
Native prefill chunks stop at visual-block boundaries and use the same shared
process memory ledger as text; no media request falls through a text-only path.

The released model consumes video as timestamped image frames, not a Gemma4
video-feature payload. `DiffusionGemmaVideoFrames` samples one frame per second
for clips up to60seconds, preserving memory-backed asset ownership and processing
each decoded frame before retaining its resized pixels. This follows the
[documented image-frame modality](https://ai.google.dev/gemma/docs/diffusiongemma/model_card).

`ModelMediaPolicy.advertisesMedia` enables discovery and multimodal template
fixtures for the native `diffusion_gemma` wrapper with a `diffusion_gemma_text`
text configuration and `gemma4_vision` tower. Text-only overlays, bare text models
and incomplete or foreign components remain disabled. The separate native factory
still validates the checkpoint before inference. This capability is not catalog
activation or a claim that all release qualification has completed.
Fused multi-row GPU execution remains unimplemented. Page-backed storage and
native checkpoint transport below have separate qualification boundaries.
Prepared media can reuse compatible native prefixes under the identity and
boundary rules below; registry modality publication remains a separate action.

The provider's optional `pressure-signals` beta reuses the existing typed
capacity failure path for pre-accept shedding: a refused request keeps the
native engine completely untouched and the enriched `inference_error` may carry
the additive `retry_after_ms` and `shed_reason` fields documented in
[protocol messages](../reference/protocol-messages.md#pressure-and-drain-signals).
With the beta off the inference failure mapping and frame bytes are unchanged.

## Resident text-prefix reuse

`PrefixCachePolicy.diffusionResidentConfig` preserves the existing
`DARKBLOOM_PREFIX_CACHE_MEMORY` opt-in and global kill switch. It allocates a
bounded in-memory snapshot partition inside the slot's existing KV grant.
This does not construct SSD storage or advertise durable cache holders.

`DiffusionGemmaResidentPrefixCache` stages compact, bit-preserving copies of
complete full/windowed encoder state, retaining the virtual ring cursor. It
publishes only after successful native completion and discards canceled/failed
staging. Exact repeats may restore the whole prompt; changed/appended prompts
reuse aligned cold-prefill boundaries. The first shared boundary and deepest
eligible endpoint remain distinct so a new conversation branch can still reuse.

The cache is bound to one immutable model owner/epoch, template, numerical
profile and trusted scope. Local native requests receive an opaque per-application
scope shared across their request facades; existing model scopes are unchanged.
Remote requests still require the coordinator's scope. An absent scope is cold.

`EngineV2Bridge.submitTokenized` carries the claimed native reservation through
submission. If a cache budget changes between planning and submission, the
engine may serve cold but cannot grow beyond the already claimed allowance.
Snapshots, active rows and restore/capture overlap remain accounted during
resize and retirement. Usage reports the actual skipped prefill tokens as an
in-memory snapshot hit, never as zero-copy paged residency or an SSD hit.

### Prepared media identity and boundaries

The provider requires readable integral image dimensions and charges the header
pixels before raster decode. Video admission uses the largest coded, natural
or transformed frame across the video tracks. The shared
`ISOBMFFDisplayMatrices` evaluator composes track and movie display transforms,
rounds bounds outward at fractional pixel edges and refuses malformed or
perspective matrices. When a video has multiple tracks, the admission bound
covers every association between the container transforms and the dimensions
returned by the SDK. Qwen's leader and worker use the same pixel accounting
before preprocessing.

`MultiModelBatchSchedulerEngine.streamChatCompletion` binds native media to the
evaluated features, ordered span kinds/geometry, attention and position policy
using `EngineV2VisionPrefill.PreparedSubmission.hybridPrefixIdentity` while the
vision preparation reservation is still owned. The bridge and native cache use
the same media-bound authenticated scope. The identity is never accepted from
caller metadata, filenames or URLs, and vision preparation still runs before
lookup. Changed pixels, ordering, model/template/numerics or tenant cannot reuse
another request's state.

`DiffusionGemmaPrefillGeometry` preserves the actual cold-prefill schedule around
whole bidirectional blocks. Resident exact matches may restore the full prompt;
append restores must land on a boundary of the current request's cold schedule.
Native media donors preserve a stable branch point rather than a coincidentally
aligned truncated endpoint. Version2 native media checkpoints use exact-boundary
content digests from `NativeDiffusionCheckpointKeys`, then the store's existing
HMAC and authenticated encryption. They do not round positions to an AR block
grid. Text-only native and autoregressive checkpoint alignment rules are unchanged.
Old version1 native checkpoints fall back cold under the new layout namespace.
No chunking, masking or arithmetic is changed to manufacture a hit. Capture bookkeeping and
additional eligible snapshots remain within the native request/cache allowance.

The native codec binds the manifest's typed media digest and validates restore
geometry before destination allocation. It retains the native block layout and
does not set the AR `mediaTargetOnly` flag or fabricate an assistant state.
`EngineV2Bridge.submitTokenized` keeps this native planner separate from Qwen4's
three-axis media checkpoint path.

Native media exact-boundary keys are not coordinator fixed-block chain hashes.
The bridge therefore does not publish fixed-block holder anchors for these
entries; actual native skipped-prefill usage still reaches API/accounting.
Text/Qwen4 holder advertisement is unchanged. Coordinator media-aware routing
hints need their own explicit compatible contract and qualification.

### Pre-media multimodal prefix keys and media content descriptor proposal (default off)

`DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS` (default off, forwarded at its exact
value by the LaunchAgent) adds provider-side derivations behind
`EngineV2MediaPrefixCacheKeys` and `EngineV2MediaContentKey`
(`provider-swift/Sources/ProviderCore/Inference/EngineV2HybridPrefixIdentity.swift`).
This is an unwired provider-internal proposal, NOT a format agreed with
T4-MLX/T4-PLAT: it does not interoperate with T4-MLX's landed
`darkbloom-block-chain-v2-media` chain or T4-PLAT's HMAC media keys, has no
shared golden vectors, and must not be enabled with those flags until the
owners agree a contract. Off returns nil before inspecting any array or bytes,
leaving the parent media-bound keys and ingest path unchanged; rollback is
unset or `0`.

- Pre-media blocks: whole blocks strictly before `firstMediaTokenOffset`
  (integer floor division) hash with the parent v1 `CBv2BlockHasher`, the
  original non-empty tenant `cacheSalt` verbatim as `scopeID`, and the same
  prompt contract and tokens; nil/empty `cacheSalt` fails closed
  (`missingTenantSalt`). The media-bound checkpoint salt is no longer folded
  into those blocks, so changed media does not invalidate earlier text/system
  blocks. Blocks holding or following the first media span keep the caller's
  media-bound scope — not the SDK v2 media chain. Attention contract and
  pre-media prompt-position rows are plan metadata only, not folded into v1
  token block hashes.
- Provider-internal content descriptor proposal: `EngineV2MediaContentKey.key`
  derives `SHA256("darkbloom.media-content.v1" || framing)` over kind (≤ 64
  bytes), upright width/height, frame count, sampler configuration (≤ 4096
  bytes) and the SHA-256 of the canonical upright RGB8 raster, whose length
  must equal width × height × frames × 3. The raster is hashed immediately and
  never logged, retained or persisted; the content address is
  tenant-independent, so callers apply the existing tenant scope/HMAC where it
  is stored or shared. `plan` carries ordered evaluated-embedding chunk
  addresses separately. No other repo consumes this descriptor today.
- Adoption boundary: these are derivations only; there is no production
  caller and the provider stores' lookup paths do not consume the prefix
  chain. `cacheSalt` and `checkpointCacheSalt` are unchanged.
- ZDR: `PrefixCacheSubmissionPolicy.allowsMediaPrefixCacheKeys` is true only
  for the shared SSD tier, so `memory_only` requests never derive or use these
  keys. `MemoryOnlyCheckpointTier` refuses requests with out-of-band media,
  position or hybrid-media identity and remembers a refused out-of-band request
  so its donation is also refused even with a nil-media-identity manifest,
  leaving a `memory_only` media request with its cache off. The provider sets
  `CBv2Request.memoryOnly` from the sealed policy wherever no provider RAM-only
  tier is attached, so the SDK's `allowsSharedPrefixCache` gates close every
  SDK cache path independently; a slot with the private RAM-only tier keeps
  that field false because the SDK gate also closes the complete-checkpoint
  store that hosts the tier, while the memory-only receipt range and
  `usesMemoryOnlyTier` keep every call in the private tier.

### Prefix-cache advertisement coalescing and scan-failure status

`DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE` (default off, forwarded by the
LaunchAgent) coalesces the five `prefix_cache_*` heartbeat fields through
`PrefixCacheAdvertisementCoalescer`
(`provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCacheAdvertisementCoalescer.swift`).
Off sends the full advertisement on every heartbeat byte for byte as before.
On: the first heartbeat on a connection, the first heartbeat after
registration, any changed snapshot and at least every 60 s send all five fields;
an unchanged snapshot omits all five on that connection. Registration itself is
never coalesced, and `resetCapacitySession` clears the connection baseline.
Rollback is unset or `0`. The coordinator must retain the connection's last
snapshot when all five keys are absent. The send is recorded only after the
transport confirms the frame was written, so a failed write leaves the next
heartbeat full.

A complete-checkpoint `SSDHybridCheckpointStore.scanOnDisk` failure clears the
index, advertises no capability and reports `error` / `scan_failed` instead of
pending or ready with a partial index (`SSDHybridCheckpointStore+Maintenance.swift`,
`markScanFailed`).

### SSD write budget, ReadyV2 anchors and receipt sequencing

- Shared write bucket: `DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET`
  (default off, forwarded by the LaunchAgent) makes
  `SSDWriteSharedBudgetRegistry` hand one `SSDWriteRootBudget` per ledger root
  and cap to every store on that root (up to three slots), adopting the largest
  requested novel reserve; off keeps each store's own `SSDWriteRateLimiter`
  bucket byte-identical to the parent (`SSDWriteRootBudget.swift`).
- Exact admission: `DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION`
  (default off, opt-in; forwarded at its exact value by the LaunchAgent) makes
  complete-checkpoint advisory admission reserve
  `SSDBlockStore.serializedByteCount` instead of `envelope.plaintextBytes`, so
  the advisory check and authoritative charge agree on serialized size; off
  keeps parent plaintext-byte admission (`SSDHybridCheckpointStore+Write.swift`,
  `Config.exactBudgetAdmission`).
- Denial outcomes: `SSDWriteBudget.admitDetailed` returns
  `admitted`/`budgetExhausted`/`contended`/`unavailable` and
  `SSDWriteAdmissionMetrics` counts fixed labels exposed at local `/metrics` as
  `darkbloom_ssd_write_budget_admissions_total{reason=...}`. The coordinator
  wire outcome is unchanged (`write_rate_limited` still covers ledger denials).
- ReadyV2 anchors: default `publishReady` keeps the parent positions-driven
  announcement (`parentReady`, ignoring empty `positions`). With
  `DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS` (default off, opt-in) it announces
  the full currently fresh durable anchor set for the prompt chain (indexed,
  safe file, fresh chain within read-byte and stage-time caps), ascending with
  the deepest as `finalAnchor`; more than 16 fresh anchors keeps the earliest
  checkpoint plus the deepest 15, and an unchanged bounded set is not re-sent
  within a request (`ReadyReceipt.announcedAnchors`). This is not ReadyDedupe:
  across requests unchanged lower anchors can still be re-announced.
- Receipt sequencing and epoch: `PrefixCacheEvidenceSequencer` restarts its
  sequence at 1 only when the cache epoch changes and revalidates the live
  capability after sequence allocation before emission; same-epoch capability
  changes and transient withdrawals keep the sequence increasing.
  `SSDCacheEpochStore` refuses an out-of-range persisted `nextSequence` by
  rebuilding the epoch, keeps ownership across a transient read/write failure,
  and disowns a record that was read and is malformed or foreign so the
  capability withdraws; disown clears the process ledger only if the disowned
  generation is still current. With
  `DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR` (default off, opt-in) an SSD
  lookup hit with no measured stage carries `0` and is emitted at the
  sequencer's conservative `>= 1.0` ms floor; off keeps parent dropping
  (`EngineV2RequestUsageSignal.swift`).
- LaunchAgent forwarding: all provider Track 4 switches above and the four
  SDK-read switches (`DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS`,
  `DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT`, `DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX`,
  `DARKBLOOM_PREFIX_RECURRENT_PROMPT_END`) ride `inferencePassthroughEnvKeys`
  at their exact values.

## Native durable transport boundary

`SSDCheckpointTransfer` distinguishes autoregressive and native-block plans,
imports and stage tickets. `SSDHybridCheckpointStore.stageNativeBlock` reuses the
same DBK3 streaming encryption, authenticated file identities, epoch checks,
file coordination and cancellation cleanup. It requires a shared process budget
and a nonempty trusted scope; native write buffers also take a process host lease.
The SDK import retains its provider refund callback through adoption and the
last borrowing request, not merely until the store hands out its ticket.

Native-block lookup may retain the entire prompt: diffusion does not need the
AR last-token forward to produce the first canvas. This exception is confined
to the explicit native backend layout; autoregressive hashing and final-position
replay remain unchanged. The native codec independently validates tensor geometry,
chunk policy, artifact/build/numerics and the request's full output reservation.

`EngineV2SlotFactory.prepareDiffusionPrefixCache` now connects the native store
through ordinary slot construction. It honors the model-scoped SSD activation
policy and global kill switch, requires the verified load hash and prompt
contract, and binds the actual binary, immutable loaded metallib, OS and native
execution settings. Missing prerequisites disable the cache, not those checks.
The existing Secure Enclave key hierarchy remains the production path. Explicit
isolated tests may use ephemeral software keys; they do not qualify process-restart
warmth or the release-signed key boundary.

The deadline decision records which rule set priced the prefill rate it
projected with (`prefill_rate_source`, `IsolatedPrefillAdmissionRate.resolveWithSource`,
`EngineV2Bridge+Admission.swift`); the rate and the verdict are unchanged.
`EngineV2Bridge.submitTokenized` stages native checkpoints before admission using
the same receipt, deadline and shared-budget cleanup path. The engine consumes
only a matching native ticket. `DiffusionGemmaPrefixPersistence` keeps a distinct
donor reservation through asynchronous write completion, including when the RAM
bank evicts its copy. Disabling `DARKBLOOM_PREFIX_CACHE_MEMORY` disables persistent
RAM retention, not the bounded working buffers needed to capture/import a disk
checkpoint. Usage distinguishes those disk hits from resident snapshot hits.

Native encrypted-cache execution has separate authenticated loopback HTTP
gates in `DiffusionGemmaPrefixLiveTests` and `DiffusionGemmaMediaPrefixLiveTests`.
These fixtures require isolated ephemeral keys and distinguish actual disk hits,
RAM-disabled execution and changed-key cold reloads from persistent-key warm
restarts. Their results are not signed-runtime or hosted-routing evidence.
`DiffusionGemmaEncryptedHandlerLiveTests`
separately exercises the ordinary provider handler and actual encrypted WebSocket
traffic with a fixture coordinator and tenant, not production identity approval.

## Provider prefill fairness gate

`DARKBLOOM_PROVIDER_SCHED_FAIRNESS` (default on; `0`/`false`/`no`/`off` disables) adds an admission gate at the
`EngineV2Bridge.submitTokenizedAttempt` submission boundary
(`EngineV2Bridge+SchedulingFairness.swift`, `ProviderSchedulingFairness.swift`).
With the switch off, `schedulingFairness` is nil: no gate wait, permit or
timer runs, the added bookkeeping sets stay empty/no-op, and the parent
submission path runs. On, interactive and standard prompts bypass the gate;
long prompts take a bounded FIFO lane
(`DARKBLOOM_PROVIDER_SCHED_FAIRNESS_MAX_LONG_PREFILLS`, default 1) whose
permit releases at the first token, terminal end, refusal or cancellation.
Owner local requests, loop-exit continuations, calibration probes and
task-local-marked pair warm-ups bypass; caller-supplied ids cannot select a
bypass. Cancellation, task cancellation, shutdown and the retained-fault fence
wake queued waiters, and a promoted long prompt stays tracked until pending
registration so cancellation in that window is consumed before admission. A
parked long prompt releases its prompt-preparation share and holds no service
allowance, KV reservation or prefix staging. The gate changes admission order
and overlap only: tokenization, sampling, prompt tokens and KV accounting are
untouched, while token/logit parity under changed batch composition is
unmeasured and remains an ON gate. It composes with the SDK scheduler's own
mixed-step fairness (mlx-swift-lm `CBv2MixedStepPromptChunkTests`) and
coordinator shared-Mac routing rather than replacing either. See the
[design record](../design/provider-scheduling-fairness.md).

## Page-backed serving admission

For the native family, explicit `engine_v2_kv_backend = "paged"` selects segmented
page storage followed by the unchanged native SDPA arithmetic. `auto` still
selects contiguous storage. The ordinary scalar paged decode kernel is not used
for diffusion canvases; its reduction failed the native exactness gate.

`DiffusionGemmaProviderBridge.make` requires `GlobalKVCacheBudget` for page-backed
serving and passes its synchronous process owner into the native engine.
`CBv2NativeBlockPagedMemory` binds that engine to AdmissionV2's physical floor:
the same nominal request pages and evaluated pool backing are charged once;
native canvas/gather buffers, cache partitions and transfers remain additive.
Allocation coverage is withdrawn before its actual owner releases the charge.
Budget reductions preserve outstanding obligations rather than refunding
unfinished work. Snapshot eviction cannot refund an asynchronous donor's lease.

The shared segmented paged pool (`PagedKVBackend.segmented`, used by the
provider's `EngineV2Factory.makeSegmentedPagedBackend` and by cluster stage
hosts) resolves a segment tail policy from model type, GPU, nominal context,
grant and segment target. The default `.powerOfTwo` keeps parent layouts and
checkpoint fingerprints byte for byte. Opt-in
`DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL=1` selects `.boundedQuantum` only for
qualified unquantized M5 A3B pools with the 512 MiB target; the provider
forwards it at the operator's exact value (`LaunchAgent.inferencePassthroughEnvKeys`)
and carries the SDK-resolved policy through its retention-carrying constructor.
A fresh demand past one full segment then uses full segments plus one tail
padded to `maximumUsablePages / 64` usable pages, cutting long-context segment
count and gather binding passes without changing tokens or arithmetic. Padded
tail ranges are charged at padded size. The paged checkpoint storage plan carries
the pool's policy and `PagedKVGroup.planImport` rejects a mismatched staging
layout as defense in depth (normal EngineV2 imports derive plan and pool from
one config), while provider storage identity (`CompleteCheckpointStorageIdentity`)
binds `storage.segmentTailPolicy` only when non-parent and refuses cross-layout
restore. M5 throughput and peak-memory qualification are unrun.

Encrypted imports distinguish process-owned native destinations from the older
provider-held reservation path through `SSDCheckpointImportPlan`. Provider host
I/O stays separately charged; no second global reservation is taken for native
destinations already covered by engine admission. The consumed ticket's lease
survives until the borrowing request drops its buffers, including during shutdown.
Storage selection also binds the native checkpoint numerical fingerprint.
`PrefixCachePolicy` includes forwarded inference settings from both the process
and slot so rolling back a kernel cannot restore its unqualified KV bytes.
Media stream placement is excluded, and MiMo switches remain model-scoped.

The process ledger's memory-only tier release path follows the same ownership:
`GlobalKVCacheBudget.yieldMemoryOnlyTier` returns whether unpinned eviction
covered a refused charge's shortfall, and a memory-only restore pins its entry
until the restore finishes (`MemoryOnlyCheckpointTier.stage`,
`MemoryOnlyCheckpointPool.endUse`). A pinned entry stays charged and wired, so
the ledger does not treat it as reclaimable during an in-flight restore; see
[the RAM-only tier](prefix-cache.md#ram-only-tier-for-memory_only-requests).

Qwen4-35B-A3B slots with a paged complete-checkpoint store can opt into the
near-prompt-end demanded checkpoint cut with `DARKBLOOM_QWEN4_NEAR_END_CHECKPOINT`
(`EngineV2Factory.qwen4NearEndCheckpointEnabled`; affirmative `1`, `true`, `yes`
or `on`, trimmed and case-insensitive; default off).
`EngineV2Factory.demandedLatestCheckpointMinimumTokens` receives the environment
threaded through `EngineV2SlotFactory` and `EngineV2Factory+Production.swift`,
and returns the store floor for `qwen4_moe` and `qwen4_moe_text` only on a paged
store in an accepted layout; dense Qwen keeps its existing return and other
models retain their independent gates. The LaunchAgent forwards the key at its
exact value to installed services. The cut changes the Qwen4 prefill partition,
so cold-versus-warm token parity with and without MTP is a pending hardware
qualification before enabling; unset or an off value preserves the parent
partition and checkpoint placement.

`DARKBLOOM_PREFIX_CHECKPOINT_GENERATED=1` selects a separate complete-checkpoint
numerics fingerprint. Unsetting it or setting `0` restores the original identity,
so a restart cannot import generated state into a prompt-only engine. A terminal
checkpoint can extend the local proof, but `PrefixCacheEvidenceSequencer` limits
the advertised anchors and saved tokens to the lookup prompt. See the
[SSD checkpoint contract](../reference/ssd-kv-cache.md).

Explicit selection does not qualify the full rollout: native fused batching,
media/long-context/resize matrices, signed restarts and actual transport still
require their own evidence. No default performance claim follows from the
storage backend name.

## Request controls

The local Responses adapter accepts `input_image` with a string `image_url`
and translates it to the same canonical image part used by Chat Completions.
`OpenAIContentPart.init(from:)` preserves the URL/data bytes and message order;
the normal media ingest and memory checks still apply. Uploaded image `file_id`
references are rejected at decoding because this runtime has no uploaded-file
resolver. They are not silently replaced by text-only inference. The built-in
text-only SDK engine also recognizes these translated parts as media and refuses
them. This protocol mapping is shared by models; native diffusion math is unchanged.

Required/named text tools use `ToolChoiceEnforcementPolicy.forcedStrategy`'s
structured post-validation: native sampling is unchanged, and complete calls
are withheld until name, schema and cardinality validation succeeds. This is
not an autoregressive grammar applied to provisional canvas tokens.
`ToolStreamPreparation` selects strict Gemma framing only for `diffusion_gemma`;
the parser does not repair generated names or values. `DiffusionGemmaChannelSplitter`
recognizes the initial thought envelope and preserves marker-looking bytes after
content begins. A successfully parsed call does not guarantee that the model
copied a requested argument correctly; semantic fidelity remains a separate gate.
Both native empty-thought spellings, with and without the newline, are recognized.

`LocalTokenizerLoader` resolves an absent `clean_up_tokenization_spaces` to
false: for the DiffusionGemma processor through the SDK's
`DiffusionGemmaTokenizerConfiguration`, and for every other processor in the
loader itself. Explicit Boolean metadata is retained. This avoids altering
literal punctuation and spaces inside quoted arguments after token generation.
The metadata files, input IDs and native sampling are unchanged. Exact decoding
does not repair an incorrect value already present in generated tokens.

The released template defaults thinking off unless its binary `enable_thinking`
input is present. `DiffusionGemmaReasoningControl` maps explicit positive effort
aliases to that switch; the model does not implement separate effort levels.
Explicit booleans keep precedence and absent controls retain the checkpoint
default. Unknown effort aliases are rejected before generation rather than
accepted without effect. Chat and Responses share this provider rendering policy.

Output routing uses that same resolved switch. If thinking is disabled but the
model generates a nonempty native thought, `NativeToolStreamRouter` fails before
publishing it. Empty envelopes containing only framing whitespace remain valid.
The router cannot resume after this violation, invent a missing channel closer,
or promote a tool-like example inside an unclosed thought into an invocation.
Enabled reasoning remains a separate typed channel; literal markers already in
content or quoted tool arguments remain data. This is an output-control safeguard,
not a repair of the model's generated protocol or semantic accuracy.
For required/named tools, this remains a typed `toolChoiceViolation` (422 with
the existing model-noncompliance reason), preserving bounded failover and the
provider-reputation exemption rather than reclassifying it as a node fault.

The coordinator planner mirrors these controls in
[coordinator/promptsidecar/src/diffusion.rs](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/promptsidecar/src/diffusion.rs) (`apply_reasoning`). Swift's
`ChatTemplateFixes` and the Rust `gemma4` input hook share native turn/tool-schema
normalization for the exact family. Input-format reuse does not broaden
`Gemma4TemplateFix.applies` or `Gemma4ToolConstraintContract.supports`, which
remain part of autoregressive grammar eligibility. The production prompt-parity
gate compares actual artifact token IDs and scoped block hashes, not just
request success or token counts.

`EngineV2VisionPrefill.prepareDiffusionUserInput` applies the same normalization
after secure ingest, preserving separately owned decoded images/video and user
content order. Image/video parts in non-user messages are refused before decoding
because the current ingest does not retain those assets; they are never silently
dropped. This restriction is native-family scoped.

`ProviderModelContainer` distinguishes autoregressive and native diffusion
ownership. Both `ProviderLoop` and `StandaloneServer` keep their existing
integrity, load admission, post-load checks, reslice and failure-unwind ordering.
`EngineV2ServingPreparation` never invents an AR target or assistant for diffusion;
ordinary MTP upgrade retains its existing target eligibility and object identity.

The [Qwen 3.6 switches](../reference/configuration.md#qwen-36-mtp-and-demanded-checkpoints)
control autoregressive drafting and paged SSD checkpoints. They do not change
native block planning or resident prefix reuse. Even with constraint spans and
grammar drafting enabled, the pinned SDK excludes constrained rows with a
nonzero presence or frequency penalty (`EngineLoopV2.mtpPenaltiesEligible`).
For Qwen 3.6, the card's default `presence_penalty` of `1.5` therefore keeps
constrained rows target-only while unconstrained rows can still draft.

The Qwen4 cohort threshold in `SDKFeatureDefaults` (`DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS`)
controls autoregressive drafts, not native block width. The SDK default is `5`
for both Qwen4-35B-A3B (`qwen4_moe`) and other Qwen4 targets (such as
Flash-Next). A3B can draft through four decode rows on all chips; Flash-Next
still speculates on only one row. `SDKFeatureDefaults` no longer injects `2` on M5 Max and M5 Ultra
and strips marked `=2` inherited from a 0.10.26 parent while preserving explicit
operator overrides (`=2` for 0.10.26 solo-only rollback, `=4` for 0.10.25 c4-off
rollback, `=5` for the explicit SDK default). It does not disable the native
block planner or limit how many native requests the bridge can admit.

Gemma 4's default-off CBv2 decode tuning switches
(`DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE`, `_MTP_ROW_WIDTHS`,
`_PARALLEL_ARGMAX`, `_IDLE_WAKE` with `_LONG_BACKOFF`/`_COALESCE`, and the
shared `DARKBLOOM_CBV2_STEP_HOTPATH`) are forwarded by
`LaunchAgent.inferencePassthroughEnvKeys` at the operator's value and change
no provider default, scheduler geometry or native block planning. Inside the
SDK they do change MTP accepted-prefix width, decode projection arithmetic,
argmax reduction selection or idle-wake timing. The seam-wide certified-token
rollback, T3-KER group32 opt-in and T3-CB switches are forwarded at their exact
values. `ServingPerformanceProfiles.runtimeOverridesAreAbsent`
classifies Gemma switches like Qwen4's: kernel, fusion, scheduling and
default-off switches at their restoring/default values keep a reviewed
profile; on values, geometry/capacity overrides and unknown Gemma keys drop
it, while `SDKFeatureDefaults`-injected release defaults are ignored.

The AR first-token forecast, including the optional fixed-grid finishing
claim projection, does not estimate diffusion convergence.

Autoregressive prefix-cache eligibility and SSD checkpoint layout are separate
from native block planning. The tool-schema cache bypasses
(`GemmaToolUnionTypeCache`, `GPTOSSToolSchemaCache`) inspect only the tools
that are rendered into the prompt, so a `tool_choice` of `"none"` or a named
tool no longer turns caching off because of an unrendered tool. The
tool-history bypass (`ToolCallHistoryNullCache`) no longer applies to
caller-argument families (`TemplateJSONOrder.rendersCallerArguments`:
Qwen4-35B-A3B `qwen4_moe`, `qwen4_moe_text`, and Inkling 2), whose prompt
contract preserves JSON `null` in history tool calls verbatim.
`Qwen4SegmentTokenCache` keys tokenized segments by a scoped SHA-256 digest
with least-recently-used eviction and a 30-minute sliding expiry, and is
disabled by `DARKBLOOM_PREFIX_CACHE=0`. Delta checkpoint layouts are listed in
the [SSD KV cache reference](../reference/ssd-kv-cache.md). None of these change
native block planning, diffusion canvases or resident prefix reuse.
`DiffusionGemmaProviderBridge.make` does not enable that forecast; existing
absolute-expiry checks remain in place. Native first-block projections and fleet
routing need separate qualification before serving activation.

### Qwen4 serving boundaries

With no thinking control or reasoning budget, Qwen4 MoE text requests with
`logprobs: true` or an output limit of 1–1,024 default to answer-first even
when planned. The native planner takes the smaller of `max_tokens` and a
positive `max_completion_tokens`, or the sole supplied limit. With
`DARKBLOOM_MAX_COMPLETION_TOKENS=0`, the provider ignores the alias for
generation but still checks the planner's limit. `ChatTemplateControls.compatiblePlan`
drops scope, receipt nonce and demand if the limits differ or a thinking
rollback changes the prompt. Explicit controls, media and JSON defaults
retain their earlier precedence.

Normal paged A3B serving uses complete SSD checkpoints when eligible. It
does not host the hybrid RAM bank: `PrefixCachePolicy.hybridConfig` leaves
`permitsPagedStorage` false, including with memory caching enabled.
`EngineV2Factory` also leaves the short and latest demanded minima unset for
A3B. The SDK's authenticated fixed grid does not enable extra cuts. Enabling
either feature needs provider memory and partition qualification first.
Where both banks are active, the bridge compares saved work before staging;
only engine adoption earns a hit. Independent tier proofs precede one terminal.
Changing builds or assistant codecs cold-misses existing checkpoints.

### Client budget markers

Provider request preparation strips Claude Code's
`\n{0,2}<total_tokens>\d+ tokens left</total_tokens>` marker from system and
developer content through `ClientBudgetMarkers.strip` before response-format
and tool-choice instructions and before family normalization. Inbound decoded
requests, local requests reaching the scheduler, `ChatTemplateFixes.normalizeMessages`
(dictionary and typed overloads), `ToolChoicePromptPolicy.prepare`, GLM-5.3
text/media/cluster paths and Nemotron 3.5 Super's request plan apply the same
guard. A system message is dropped only when a removed marker leaves it
whitespace-only; messages without a matched marker, including empty or
whitespace-only system messages, and user, assistant and tool content are
unchanged. The coordinator prompt sidecar mirrors the strip before family
dispatch and caller-JSON capture, and both sides use
`darkbloom-request-normalization-v10` for these prompts.

## Native liveness and actual retirement

`CBv2NativeBlockEngine` uses the shared monotonic admission, prefill, generation,
backpressure and absolute-safety leases. A completed native refinement quantum
refreshes generation liveness without being counted or emitted as output.
Duplicate work watermarks do not refresh a lease; the safety ceiling still
bounds nonconvergence. The provider passes its existing legacy-timeout rollback
selection; ordinary AR behavior is unchanged.

An independent watchdog observes session construction and blocking native
quanta. It sends typed terminal usage and marks the engine unhealthy, but does
not mutate GPU arrays, page state or capacity owners. Its wake-up path scans
leases even when every row is paused. Cancelled waiting work is checked again
after a blocked factory returns, before constructing another session.

`submitWithRetirement` returns a generation-bound ownership acknowledgment
separate from the stream's terminal. `EngineV2Bridge` returns the terminal to
the client but retains process memory, staged checkpoint resources and request
identity until that acknowledgment. The engine queue drops actual resources
before acknowledging. A permanent wedge therefore retains its memory claim;
elapsed time never authorizes a refund or a second model load over live arrays.
Heartbeat state exposes native watchdog failure while those owners remain.
These mechanisms need component and full-model qualification; they do not turn
local tests into hosted or signed-runtime certification.

## Ordinary CLI benchmark

`ModelBenchmark.run` routes `diffusion_gemma` through
`EngineV2Factory.runDiffusionGemmaBenchmark`, not `LLMModelFactory`/`TokenIterator`.
The offline benchmark uses the native slot factory, normal padded-load permit,
fresh equal pre/post-load weight hashes, production single-slot KV grant and
post-load headroom gate. It applies the same `MLXMemoryGuard.configureOnce`
allocator ceiling and bounded reusable-buffer policy as ordinary serving before
loading; slot admission alone does not configure that process-wide policy.
Contiguous requests reserve the native engine's exact
estimate in the shared ledger; segmented pages own their process reservation.
Cancellation drains native work before returning its memory allowance.

The baseline disables both prefix tiers and ordinary MTP, retains the checkpoint's
diffusion recipe, and uses explicit reasoning off, temperature1 and seed341.
It measures prefill separately from first committed output and counts generation
over prompt-complete through finish, including the first block's work. Raw API
completion usage includes EOS; committed benchmark tokens exclude terminal EOS
but may include native channel framing. This is not a visible-token speed-target
certification or an aggregate batching claim. AR throughput/scheduler/teacher-
forcing/parity diagnostics are not silently applied to diffusion.

The slot, request and model owners are retired before the final allocator-cache
clear. The benchmark creates no listener, uploaded artifact or persistent cache.
See `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+DiffusionBenchmark.swift`
and `EngineV2Factory+DiffusionBenchmarkIterations.swift`, and
`provider-swift/Sources/ProviderBenchmark/ModelBenchmarkNativeDiffusion.swift`.

## Gemma 4 native chat encoding

Gemma 4's served chat template (`chat_template.jinja`, sha256 `94899c0f…`) is
the only template route for its text prompts. With the tri-state
`DARKBLOOM_GEMMA4_NATIVE_ENCODER` flag (default `off`; `shadow` serves
swift-jinja and compares the native render off-path; `on` serves it) and only
for `gemma4` and `gemma4_text` artifacts whose served template hashes to that
artifact, the tokenizer bridge (`LocalTokenizerBridge`) renders prompts with
`Gemma4NativeChatEncoder` instead of swift-jinja: the same system/tool block,
message loop, tool-call and tool-response formatting, thinking channels,
multimodal placeholders (`<|image|>`, `<|audio|>`, `<|video|>`),
`strip_thinking` and generation-prompt suffix, byte-for-byte identical to the
template render (815-case parity suite). The prompt token cache still encodes
the rendered prompt piecewise when a scope is present. A load-time token-array
self-check compares fixed probes against swift-jinja before `on` serves any
prompt; the first 4 prompts and every `DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY`
(256) prompts are compared (synchronous for the first 4 in `on`, background
after, off-path in `shadow`); a disagreement disables the native route for that
tokenizer in `on`, and stops shadow comparisons in `shadow`. `VERIFY=0`
disables all sampled comparisons, including the first 4; the load-time
self-check still runs. The prompt contract renderer stays `swift-jinja-request-date-compatible-v4` in every
mode: the native render is byte-identical to the served template (same token
IDs), so an environment flag or unverified self-check never claims a different
contract identity. Any other model type, template hash, unknown input shape or renderer
error falls back to the unchanged swift-jinja route (`TemplateRenderStack`);
with the switch off none of the native renderer runs. See
[configuration](../reference/configuration.md#memory-and-media-budgets).

With `DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER` (only read when
the native encoder is `on`), `Gemma4NativeChatFastEncoder` replaces the parent
native renderer's value bridge and loops (`Gemma4NativeChatFastEncoding.swift`)
with exact-type casts, unsorted lookup pairs, an indexed role scan, ASCII
trimming/short-circuits, byte-scanned `strip_thinking` for ASCII text, and a
one-time locale-collation rank probe for ASCII letter/digit/underscore schema
keys. Non-ASCII text, other keys and collation ties keep the parent string and
`localizedCaseInsensitiveCompare` paths; output bytes, errors and token IDs are
identical to the parent renderer (815-case parity, randomized/Unicode edge
parity, and the same load-time self-check and sampled verification). Setting
`0` runs the parent native renderer unchanged.

## Co-resident model memory and lazy weights

`DARKBLOOM_UNIFIED_MEMORY_BUDGET=1` applies class ceilings inside the
existing process ledger. Pending loads retain their setup KV allowance while
completed weight phases move to measured usage. Runtime KV, host buffers and
native allocations each use their own owners. Only unmaterialized commitments
reduce measured headroom. A policy shrink can block growth but still permits
release. Unset or `0` restores the original ledger at process start. The
allocator governor is independent.

The [co-residency simulator](hardware-support.md#co-residency-hardware-simulator-and-canary-proof)
compares physical KV release with demand-backed KV where a grant shrink
changes only the admission limit. Measure actual pressure before choosing
the policy on a host.

Provider inference adds `DARKBLOOM_CORESIDENCY_MM` for load-time
multi-model memory arbitration and `DARKBLOOM_MMAP_WEIGHTS` for the SDK's
memory-mapped weight loader. Both are forwarded through the LaunchAgent
passthrough list and documented in the
[configuration reference](../reference/configuration.md#memory-and-media-budgets).
The planner's reclaim-before-evict, KV-slack-before-eviction, LRU victim and
anti-thrash rules and the mapped loader's range, ownership and fallback
contracts are in [Hardware support and the provider memory model](hardware-support.md#co-resident-model-memory-opt-in).
Both switches default off independently. Keep mapped weights off for Gemma 4:
with mapping enabled the 26B QAT 4-bit model emitted zeros after the first token.

## Qwen4 fallback detokenization

The production factory selects the eligible incremental byte decoder first.
With incremental decoding explicitly off and a verified byte vocabulary, `DARKBLOOM_QWEN4_DETOK_BATCH=1` enables a
batched segment decode, plus context on restart, for a multi-token push on `qwen4_moe` and
`qwen4_moe_text`. Native completion tracking retains its original factory.
Batching defaults off. With incremental decoding disabled, removing the batch
override restores per-token decoding. Clear both overrides and restart the
provider to restore the defaults. Any explicit Qwen4 batch override, including
`0`, disqualifies the reviewed serving profile.
The LaunchAgent forwards the explicit value.

## Code map

| Concern | Implementation |
|---|---|
| Native factory and separate container | `libs/mlx-swift-lm/Libraries/MLXVLM/DiffusionGemmaModelFactory.swift`, `DiffusionGemmaModelFactory` |
| Block engine admission, scheduling and retirement | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/NativeBlockEngine.swift`, `CBv2NativeBlockEngine` |
| Model-specific session and reservation policy | `libs/mlx-swift-lm/Libraries/MLXVLM/DiffusionGemmaEngine.swift`, `makeNativeEngine` |
| Provider assembly from an admitted native container | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/DiffusionGemmaProviderBridge.swift`, `make` |
| Native/AR ownership through load and retirement | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/ProviderModelContainer.swift`, `ProviderModelContainer` |
| Shared slot preparation dispatch | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2SlotFactory+Native.swift`, `EngineV2ServingPreparation` |
| Literal-template/context bridge | `provider-swift/Sources/ProviderCore/Inference/Prompting/LocalTokenizerLoader.swift`, `LocalTokenizerBridge.applyChatTemplate` |
| Gemma 4 native chat renderer (opt-in) | `provider-swift/Sources/ProviderCore/Inference/Prompting/Gemma4NativeChatEncoding.swift`, `Gemma4NativeChatEncoder` |
| Native media ingest/tower boundary | `provider-swift/Sources/ProviderCore/Inference/Vision/EngineV2DiffusionVisionPrefill.swift`, `prepareDiffusion` |
| Variable-grid media and chunk-safe embeddings | `libs/mlx-swift-lm/Libraries/MLXVLM/DiffusionGemmaProcessor.swift`, `prepare`; `libs/mlx-swift-lm/Libraries/MLXVLM/DiffusionGemmaVisualEmbeddings.swift`, `chunkLength` |
| Typed native/AR encrypted transfer | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDCheckpointTransfer.swift`, `SSDCheckpointImportPlan`; `SSDHybridCheckpointStore+Read.swift`, `stageNativeBlock` |
| Native portable state and destination leases | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/DiffusionGemmaPersistentPrefix.swift`, `DiffusionGemmaPersistentPrefixCodec`; `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/NativeBlockCheckpointImport.swift`, `CBv2NativeBlockCheckpointImportPlan` |

## Provider tool-call and structured-output fences

Provider-side tool grammars and response-format checks sit beside the diffusion
block engine, but tool declarations and structured answers cross the same
request boundary:

- Gemma 4 tool-schema repair
  (`provider-swift/Sources/ProviderCore/Inference/Tools/Gemma4ToolSchemaEnforcement.swift`,
  `normalizeToolSpecs`) keeps a mapping `items.type` renderable as a String or
  a list of Strings after the shared normalizer's node budget is spent, so the
  served template renders the declaration instead of failing.
- Qwen widened tool-call grammars
  (`provider-swift/Sources/ProviderCore/Inference/FlintJSONContentAutomaton.swift`,
  `FlintJSONGrammar.Widening`) hold nested `integer` fields to integral JSON
  instead of admitting fractional spellings that validation rejects. This is
  deliberately conservative for integral float spellings (`2.0`, `2e0`), which
  the broad validator accepts but the grammar refuses.
- `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED` (default off;
  `provider-swift/Sources/ProviderCore/Inference/Tools/QwenJSONSchemaRewrite.swift`,
  `QwenJSONSchemaRewrite.validatesWidened`, and
  `provider-swift/Sources/ProviderCore/Inference/Prompting/JSONAnswerFormat.swift`,
  `JSONAnswerFormat.validate`) post-validates widened Qwen `json_schema`
  answers against the caller's original schema with the shared tri-state
  validator: decisively evaluable constraints fail, undecided ones pass
  (`format` needs `DARKBLOOM_TOOL_ARGUMENT_FORMATS`, non-literal `pattern`
  needs `DARKBLOOM_TOOL_PATTERN_REGEX`), and truncated or non-JSON content is
  refused. See [configuration](../reference/configuration.md).

- The tool-call schema guard (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD`, default on;
  `provider-swift/Sources/ProviderCore/Inference/Tools/ToolCallSchemaGuard.swift`)
  checks every call of every model against the caller's declaration as
  OpenRouter's validator reads it (`@cfworker/json-schema`, Draft 7: no
  `nullable`, formats and patterns asserted) before it leaves: repaired where
  that keeps its meaning, else refused before the response starts and dropped
  after. Each is counted by model, cause and action on `/metrics` and in the
  local [telemetry file](telemetry.md).
  A refusal before the response starts tells the request's row whether `format`
  or `pattern` alone caused it and which one function it chose, so Gemma 4's
  opt-in resample and chosen-tool retry can start (`ToolCallSchemaGuard.settle`).
  Under it the call grammars spell what the check asserts (Gemma 4's,
  `auto` and forced; the Qwen strict grammar): every cfworker format but
  `regex` as a byte automaton within cfworker's reading
  (`provider-swift/Sources/ProviderCore/Inference/Tools/ToolStringFormat.swift`)
  and integer bounds exactly, compiled only under
  `ToolConstraintSchemaCompiler.spellsFormats`. A call no sampler grammar holds
  (`auto` calls, prompt-forced Qwen 3.5 calls, GLM-5.3-Flash's calls) leaves
  whole once checked (`ToolCallExposure.Reason.checkedWhole`). The coordinator
  handler carries the request's guard setting into its detached stream task,
  including when testing rollback with GLM's scripted relay. For Nemotron
  Super, the existing `auto` validator reads the declarations received in
  the body when available. Rendering can supply a string type for a typeless
  property; this leaves the caller free to supply a number. Guard rollback
  restores validation against the rendered declarations. The guard
  decides a `format` however long the value: its check raises
  `ToolConstraintValidation.formatInputLimit` from 4 KiB to 1 MiB, so a
  grammar-held value past cfworker's own length limits (an email's 64-byte
  local part) is not left unasserted.
- Gemma 4 automatic tool calls use one scheduler decision for the frame
  guard and schema grammar (`MultiModelBatchSchedulerEngine.gemmaAutoConstraint`).
  When both apply, `GemmaGuardedAutoConstraint` uses the orphan guard in
  free text, including its strict response-marker rule. After the first
  opener the byte grammar recognizes every boundary. A parallel call can
  spell the next opener across several pieces, so counting only marker IDs
  would reject its valid close. The grammar permits a stop only after a
  complete call. Both policies remain active across exit-thinking: the
  continuation replays the generated prefix and exit into the constraint
  with the new budget. Grammar decline or schema-guard rollback keeps
  the eligible orphan guard alone; each switch is independent.
- Calls a request checks before its response starts leave whole, with the
  guard on or off, as in 0.10.28 (`ToolCallExposure.resolve`): a framed
  family's `auto` calls when `Prepared.validatesAutoCallsBeforeStart` holds
  and Gemma 4's auto-call grammar does not cover the streaming request
  (`Reason.autoCallsCheckedBeforeStart`; under the guard `checkedWhole` comes
  first), and Gemma 4's forced calls when a widened grammar leaves checks to
  run before start (`Prepared.checksForcedCallsBeforeStart`,
  `Reason.forcedCallsCheckedBeforeStart`, so `GemmaChosenToolRetry` can retry
  before anything has left).

Adversarial CPU-only coverage lives in
`provider-swift/Tests/ProviderCoreTests/Inference/Tools/ToolCallFuzzGemmaSchemaTests.swift`,
`ToolCallFuzzGrammarTests.swift`, `ToolCallFuzzStreamingTests.swift`,
`ToolCallFuzzArgumentsTests.swift` and
`QwenJSONSchemaRewriteWidenedValidationTests.swift`; the guard and the spelled
formats in `ToolCallSchemaGuardTests.swift` and `ToolStringFormatTests.swift`.

## Provider stream error architecture

`DARKBLOOM_STREAM_ERROR_ARCH_V2` (default on; `0`, `false`, `no`, or `off`
restores the parent path; the LaunchAgent forwards the exact value) adds a
typed stream-failure policy beside the existing wire contract:

- `ProviderStreamErrorArchitecture` in
  `provider-swift/Sources/ProviderCore/Inference/Streaming/ProviderStreamErrorArchitecture.swift`
  classifies every coordinator-facing failure into a closed `FailureKind`,
  low-cardinality `Category`, stage, retry scope, coordinator-failover and
  provider-fault flags. With the switch off,
  `ProviderLoop.sanitizedInferenceFailure` returns before reading any of it;
  with the switch on, its sanitized `InferenceFailure` keeps the same closed
  wire fields as the parent mapping.
- `LifecycleState` and the lock-guarded `LifecycleCoordinator` decide output
  claim, first-writer cancellation precedence (client, coordinator, early-end,
  owner preemption), exactly-once terminal, and a bounded same-provider retry
  budget (`RetryPolicy`, deterministic equal-jitter delays, deadline and
  elapsed budget). Only pre-output capacity/admission failures are retryable;
  output claim, cancellation and a terminal permanently refuse retry. The
  coordinator emits no wire frames or engine calls itself; callers map its
  decisions onto the existing stream terminal paths.
- CPU-only fault-injection coverage lives in
  `provider-swift/Tests/ProviderCoreTests/Inference/Streaming/ProviderStreamErrorArchitectureTests.swift`:
  switch parsing, on/off wire parity across the served error matrix, taxonomy
  flags, deterministic retry/deadline exhaustion, cancellation and output-claim
  precedence, seeded random interleavings and concurrent cancel/failure/output
  races. See [configuration](../reference/configuration.md).

## Reviewed-profile switch gate and diagnostics

The reviewed serving-profile switch gate
(`provider-swift/Sources/ProviderCore/Inference/Performance/ServingPerformanceProfile.swift`,
`ServingPerformanceProfiles.runtimeOverridesAreAbsent`) accepts an explicit
`injected` set of release defaults. Production `resolve` calls it with
`SDKFeatureDefaults.injectedKeys`, while read-only diagnostics such as
`ProviderSwitchActivationMatrix` pass an empty set so operator-set probe values
are evaluated without the calling process's applied defaults. The gate takes the
model type explicitly: the reviewed `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE` widths
(`0`, `2048`, `4096`, `8192`) are runtime overrides and drop a reviewed
profile for `qwen4_moe` and `qwen4_moe_text` (the model types in
`EngineV2Factory.qwen4DecodeStepsDefaultModelTypes`), while other model types
keep the profile. `darkbloom switch-matrix` reports both scopes and the values
whose result depends on model type; see the
[activation matrix reference](../reference/provider-switch-activation-matrix.md).

## Related

- [Provider inference engine](inference.md)
- [Hardware and memory safeguards](hardware-support.md)
- [Prefix-cache contracts](prefix-cache.md)

## Prompt token carry and incremental detokenization

Both provider switches default on. Set `DARKBLOOM_PROMPT_TOKEN_CARRY=0` to
disable prompt carry. The provider still renders the prompt. It accepts sealed
IDs only after checking the model contract, rendered prompt digest, vocabulary
and local tokenization checks. Blind requests and native Qwen4 and Gemma 4
rendering bypass carry. A failed check falls back to local tokenization.

Set `DARKBLOOM_INCREMENTAL_DETOKENIZER=0` to keep the parent factory.
The incremental path requires a verified byte-level BPE mapping, the full byte
alphabet, a pure ByteLevel decoder, cleanup disabled and the byte decode
self-check. Tokenizers with held-back byte tokens and slots requiring native
completion tracking retain `CBv2TextDetokenizerFactory`. The incremental
decoder retains incomplete UTF-8, trailing replacement-character handling and
`StopHoldback`. Token boundaries, stop matches and final flush must agree
with the parent. See the [configuration reference](../reference/configuration.md).

## Optional Qwen4 autoregressive controls

These controls apply to the autoregressive adapter. They do not determine
native block width or admission capacity. The release cohort threshold remains
`5`. An explicit `2` requests solo drafting and `4` excludes four-row
drafting. The provider discards a marked legacy `2` inherited from 0.10.26.

On builds with the additional Qwen4 controls, `DARKBLOOM_QWEN4_MTP_DEPTH_POLICY`
limits eligible M5 plans to two drafts for one row and one draft per row for
two through four rows. Five or more rows decode directly. The separate
`DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP` covers one- and two-row plans.
Both are opt-ins. Explicit cohort limits still apply. Verify-envelope prewarm
only changes load-time work on eligible M5 Ultra models.

The optional sparse, layer submission, prompt prefill, six-row head and
routed expert paths have separate dispatch conditions. See [Qwen4 support](../reference/qwen4-35b-a3b-support.md)
and the [additional controls](../reference/configuration.md#additional-qwen4-controls).
An environment value alone does not establish execution.

## Retiring rows and admission

A cancelled bridge row, or a finished one whose client already has its answer, can still occupy capacity until its pump releases the slot. The next request can wait for a bounded interval and retry admission after checking the deadline and ownership. A row that ends before its checkpoint is saved is not waited for. Set `DARKBLOOM_CANCELLED_ROW_ADMISSION_WAIT=0` to skip this wait. A retained-fault fence continues to block new submissions.
