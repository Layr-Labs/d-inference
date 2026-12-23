# Provider hardware requirements

> Last updated: 2026-12-22

Reference for what a Mac needs to run the `darkbloom` provider: the minimum
requirements, the chip families the provider distinguishes, which catalog
models load at each unified-memory size, and the disk and thermal behaviour an
operator has to plan for. For operators choosing or checking a machine. The
memory constants and the load-gate arithmetic behind the RAM table are stated
once in [`../architecture/hardware-support.md`](../architecture/hardware-support.md)
and are not repeated here.

Nemotron 3.5 Super (`nvidia-nemotron-3.5-super`) is registered for Apple M5 Max
(128 GB) and M5 Ultra (`apple_m5`, at least 128 GB of unified memory). Its
default eight-request speculating owner, serving the full 262,144-token
context, leaves 13.9 GiB of a 128 GB Mac's cap beside its activation reserve,
but a 16-image request beside it does not fit; with less memory available it
loads a narrower owner, down to one request from 85.6 GiB available. Only
256 GB (M3 Ultra) is measured on hardware. Plan about 75 GB of disk for its weights. The derivation
is in
[hardware support](../architecture/hardware-support.md#context); the slot is
described in [the inference architecture](../architecture/inference.md#managed-nemotron-super-slot).

The concurrent-image setting (on by default) does not lower Super's RAM
requirement or raise an owner's configured width. Each image must fit its full
media quote through native cleanup; see the [configuration control](../reference/configuration.md#engine-and-scheduler)
and [memory ownership](../architecture/hardware-support.md#context).

For a paired cluster, the registered Qwen3.5 and Qwen3.6 35B A3B text targets
support two equal tensor-parallel shares. Both Macs still need to pass their independent
verified-load and request-memory gates. A capability is not a throughput or
two-Mac qualification result; placement compares measured tensor-parallel and
pipeline estimates. Unequal routed shares are excluded from this path. See [routed-expert TP](../architecture/inference.md#qwen35-routed-expert-tensor-parallel)
and the [cluster memory policy](../architecture/hardware-support.md#context).

Native live inference is the default. Independent checkpoint compression can
reduce encoded older-row storage, not the native serving allocation or measured
process RAM. Optional live-packed precision retains native recent, speculative,
recurrent and assistant state; its actual rows, metadata and transient owners
determine capacity. Neither mode reduces model-load quotations, OS reserves,
activation floors or minimum serveable KV headroom. The RAM-tier table remains
subject to the same load gate. Precision controls and fallback are in the
[CLI reference](cli-reference.md#providertoml-keys-read-by-the-cli).

GLM-5.3-Flash (`glm-5.3-flash`) loads only on Apple M5 Max or M5 Ultra with at
least 256 GB of unified memory. The provider reports runtime capability
`glm5_next_v1` only on such a Mac, the catalog build additionally requires
`apple_m5` and `mlx_nax`, and every other Mac refuses the load with its chip
and memory in the reason (`GLM5NextHardwareRequirement`). On a 256 GiB host the
post-load admission is about 56.8 GB: one 262,144-token request fits, and
shorter requests run concurrently by their actual reserved tokens, at most two
or three at once because the engine's step-scratch activation check caps
running rows (`EngineV2Factory.glm5NextActivatableRows`). The provider also
refuses GLM loads and prefetches when MTP is disabled. The
[native implementation](../design/glm53-flash-native.md) does not reduce these
memory safeguards.

At full KV, GLM plans the whole 90% memory cap as GPU memory: about 247 GB on
a 256 GB Mac. The macOS default GPU wired-memory limit (`iogpu.wired_limit_mb=0`)
is Metal's recommended working set, about 222 GiB there, and Metal command
buffers past it fail with "Insufficient Memory". Set the values the production
256 GB hosts use: `iogpu.wired_limit_mb=245760` (physical memory less 16 GiB)
and `vm.global_user_wire_limit=261134011596` and `vm.user_wire_limit=261134011596`
(95% of physical memory), then restart the provider. The
[troubleshooting steps](troubleshooting.md#glm-53-flash-gpu-wired-memory-limit)
keep them after a reboot. Only the 256 GB values are defined for one Mac
(`provider-swift/Sources/ProviderCore/Diagnostics/GLM5NextWiredLimit.swift`,
`GLM5NextWiredLimit.recommendation`); they change no admission or capacity
figure. A rank of a GLM pair, which on a 128 GB Mac holds about half the
model, uses the same derivation for 128 and 256 GB, applied with
[`darkbloom cluster gpu-limit`](../reference/configuration.md#gpu-memory-limit-for-a-glm-pair)
(`GLM5NextWiredLimit.pairRankRecommendation`).

A GLM pair of 128 GB Macs serves as a pipeline only. An M4 Max can be one of
them: its part is sized to the GPU limit its macOS reports (107.52 GiB on
macOS 26). `darkbloom cluster gpu-limit` raises the limit on any Apple silicon
Mac with 128 GB or more (an M4 Max, M3 Ultra, M2 Ultra, M1 Ultra or M3 Max as
well as an M5), so where a raise makes a split fit the setup names that step
first, and otherwise says "needs more memory"
([two-Mac cluster](two-mac-cluster.md)).

Current backend behavior is owned by the
[platform's latest default branch](https://github.com/Layr-Labs/darkbloom-platform/tree/master).
Immutable external citations below preserve evidence snapshots, not current
source or proof of deployed policy.

A serving Mac can still receive $0 of `model=base_reward` for a 5-minute
period. `doctor` does not name the reason.
[Check a missing base reward](base-rewards.md).

## Registering interest for unsupported hardware

| Earn-page behavior | Meaning | Code |
|---|---|---|
| Smaller-model or production-readiness notification action | Both register the same account's selected Mac hardware; selecting different hardware permits an update | [console-ui/src/app/earn/SmallModelsInterest.tsx](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/console-ui/src/app/earn/SmallModelsInterest.tsx), `useSmallModelsInterest.ts` |
| Pending sign-in or saving state | Registration has not been acknowledged; closing the sign-in modal keeps the visible intent pending until explicit cancellation or expiry | [console-ui/src/app/earn/useSmallModelsInterest.ts](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/console-ui/src/app/earn/useSmallModelsInterest.ts) (`useSmallModelsInterest`) |
| Confirmed notification interest | The coordinator acknowledged persistence, or authenticated readback matched the selected hardware; this does not change hardware eligibility | [coordinator/api/accounts/small_models_interest.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/accounts/small_models_interest.go) (`HandleRegisterSmallModelsInterest`, `HandleGetSmallModelsInterest`) |

Follow the [authenticated registration steps](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/consumer/authentication.md#6-register-hardware-interest). Registration is an opt-in record; email delivery is a separate operation.

[Native reasoning budgets](../architecture/inference.md#native-reasoning-token-budgets)
do not widen model eligibility, memory limits or hardware qualification.

## Minimum requirements

Network providers require macOS 27 or later and current qualified App Attest
authorization. The binary build floor below is not network eligibility.
There is no other serving path; an old OS or an
installed Darkbloom enrollment profile cannot serve
([provider trust](../architecture/security/provider-trust.md)). These are provider requirements, not consumer requirements.

Native DiffusionGemma retains its vision tower and applies the existing per-frame
allocation checks and shared process budget; enabling media discovery does not
lower load, activation or KV reserves. See the [native block memory and media
contract](../architecture/native-block-inference.md). No new physical RAM-tier
or throughput guarantee follows from the capability flag.

| Component | Requirement | Code |
|---|---|---|
| CPU / GPU | Apple Silicon with Metal; `ChipFamily` recognised: `M1`, `M2`, `M3`, `M4`, `M5`, `M6` (`Unknown` still runs) | `provider-swift/Sources/ProviderCore/Inference/Engine/GPUEnforcement.swift` (`requireMetal`), `provider-swift/Sources/ProviderCore/Protocol/Enums.swift` |
| Architecture | `arm64` only; the installer refuses Intel Macs | [coordinator/api/install.sh](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/install.sh) |
| RAM | At least 8 GB to start at all ([`../architecture/hardware-support.md#context`](../architecture/hardware-support.md#context)); per-model needs below | `provider-swift/Sources/darkbloom/Start/StartCommand+Preflight.swift` (`hardware.memoryGb < 8`) |
| macOS | 14 (Sonoma) or later, the build floor; `darkbloom doctor` warns below macOS 26 (`recommendedMacOSMajorVersion`, [`../architecture/hardware-support.md#context`](../architecture/hardware-support.md#context)) but does not block | `provider-swift/Package.swift` (`.macOS(.v14)`), `provider-swift/Sources/ProviderCore/Security/BootSecurity.swift` |
| Storage | Weights per model (catalog `size_gb`) under the Hugging Face hub cache, plus the SSD prefix-cache budget (`ssdDiskBudgetBytes`, [`../reference/ssd-kv-cache.md#size-and-eviction-rules`](../reference/ssd-kv-cache.md#size-and-eviction-rules)) when that cache is active | `provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift` (`defaultCacheDirectory`), `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy.swift` |
| Network | Outbound `wss://api.darkbloom.dev/ws/provider` and HTTPS on 443; a heartbeat every `heartbeat_interval_secs` ([`cli-reference.md`](./cli-reference.md#providertoml-keys-read-by-the-cli)); no inbound port | `provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift` |
| Security posture | SIP at Apple's default configuration (no `csrutil enable --without …` exceptions) and Full Security boot (the provider refuses Reduced or Permissive Security); a logged-in GUI session for APNs code-identity attestation | [`attestation.md`](./attestation.md) |

## MiMo candidate qualification scope

The [native MiMo V2.6 candidate](../architecture/inference.md#native-mimo-v26-candidate)
has no qualified minimum RAM tier or sustained-throughput guarantee. Its
managed loader prices the complete validated load plan, including retained
trained components; a separately loaded audio codec has its own admitted owner.
WAV input conversion prices every decoded channel and the native resampling
plan. Wider accepted input formats do not reduce the activation or OS reserves
or establish a new minimum RAM tier; see `MiMoV26OrdinaryServingPolicy` and
`MiMoV26EncodedMediaIngress`.
File size, header estimates and logical permit settlement are not measured
whole-process peak residency. The configured native context is not replaced by
a smaller benchmark input bound.

The existing load cap, operator reserve, activation reserve, KV allowance and
live OS-headroom checks remain decisive. The default standing-residency policy
(rollback: `DARKBLOOM_MIMO_PERSISTENT_WIRED_RESIDENCY=0`) keeps the native weight
payload resident; without it the driver re-wires the expert tensors per command
buffer under memory pressure and decode collapses on a 256 GiB host. It
uses the shared MLX manager and computes its group ceiling after allowing the
larger of 16 GiB or 10% of physical RAM for unwired system use. It does not lower
a pre-existing manager baseline or cap other policy groups, so this is not a
process-wide unwired-reserve guarantee. A manager return is neither proof that
particular pages are wired nor a grant to load a model.

Provider 0.9.14 defaults the [exact MiMo identities](../architecture/prefix-cache.md#mimo-complete-state)
to encrypted text-prefix SSD caching. Allow disk space for useful checkpoints
under the [shared cache budget and write limits](../reference/ssd-kv-cache.md#size-and-eviction-rules).
Restoration stays inside the existing request memory admission; this does not
reserve idle prefix payloads in RAM or reduce model/OS/activation requirements.
Image, audio and video requests remain uncached. The MiMo-specific rollback is
`DARKBLOOM_MIMO_COMPLETE_PREFIX=0`; for launchd, apply it using the replacement
`darkbloom start` flow described in the [release runbook](../operations/provider-release.md).

NAX kernels additionally require the pinned core's actual device/OS/build
capability and compatible GPU streams. An M5 label alone is not eligibility;
non-NAX devices retain the native fallback. Neither component skips on another
device nor benchmark completion qualifies all RAM configurations.

Sources: `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/MiMoV26ServingLoad.swift`
(`estimatedWeightsGb`),
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/MiMoV26AudioSidecarReservation.swift`,
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MiMo/MiMoV26WiredResidency.swift` (`Bounds.safeCeiling`, `Policy`), and
`libs/mlx-swift-lm/Libraries/MLXLMCommon/Models/MiMo/MiMoV26NAXGatherQMM.swift`
(`gpuStream`, `naxAvailable`).

## Bonsai 2 qualification scope

The exact EigenLabs Bonsai 2 9B `2026-10-15-base-r2` artifact has a registered
cluster pipeline implementation. Its implementation and accounting are
[documented separately](../architecture/inference.md#two-mac-cluster-stages-experimental);
this registration does not establish numerical or hardware qualification on a
new Mac pair and does not advertise tensor parallelism.

The unchanged Prism Bonsai 2 27B MLX 2-bit payload is 8,595,477,990 bytes,
including its vision tensors. File size is not a RAM-tier qualification:
activation/KV reserves and live OS headroom remain required. The initial draft
targets M5 Max testing; no minimum-RAM catalog value, full-context guarantee or
MTP capability is introduced. `EngineV2KVBackendPolicy` selects paging for the
exact artifact ID; all existing admission checks remain in effect. The artifact
contract is in `libs/mlx-swift-lm/docs/bonsai2.md`.

The 9B main payload is 3,462,149,260 bytes at revision
`b94a52f3ce9047919dce00392a0fc6b8a7968abe`. It uses 4096-wide Hadamard blocks,
so the 27B block-1024 constant-reuse estimate does not transfer. No measured
activation floor or lower RAM tier is introduced. Text, single/multiple-image,
concurrent prefill and cache-restoration peaks must be measured on the final
source composition; all existing OS/activation/KV guards remain in effect.
The explicit 9B MTP binding adds the separate head's existing artifact
residency charge and F32 request-state reservations. Stored F16 head tensors
do not justify pricing their runtime KV or hidden history as F16. See
`Qwen35InlineMTPAssistant.requestStateAllocationSpecs` in
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35MTP.swift`; rounded allocations
and temporary live owners remain included. This adds no minimum-RAM claim.

## Chip families

| Family | Recognised as | Behaviour that differs |
|---|---|---|
| M1, M2 | `ChipFamily.m1`, `.m2` | MTP `maxRectangularTokens = 4` (`provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift`) |
| M3, M4 | `.m3`, `.m4` | MTP `maxRectangularTokens = 8` |
| M5 | `.m5` | As M3/M4, plus the provider advertises runtime capability `apple_m5` (and `mlx_nax` when the NAX kernels are available); the catalog's `required_provider_capabilities` uses these to decide eligibility (`provider-swift/Sources/ProviderCore/Models/ModelRuntimeRequirements.swift`, [coordinator/registry/provider_capabilities.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/provider_capabilities.go)) |
| M6 | `.m6` | Uses a conservative 153 GB/s nominal bandwidth and the 4-token MTP rectangle limit until physically qualified; a passing NAX diagnostic can advertise `mlx_nax`, but M6 does not claim the M5-specific `apple_m5` capability (`provider-swift/Sources/ProviderCore/Hardware/HardwareDetector.swift`, `provider-swift/Sources/ProviderCore/Inference/MTP/MTPAutomaticVerificationPolicy.swift`, `provider-swift/Sources/ProviderCore/Models/ModelRuntimeRequirements.swift`) |
| Other | `.unknown` | Treated like M1/M2 for MTP |

Chip tier (`Base`, `Pro`, `Max`, `Ultra`) is reported to the coordinator but
does not gate any model (`provider-swift/Sources/ProviderCore/Hardware/HardwareDetector.swift`,
`parseChipIdentity`).

## New 2026 desktop identifiers

The base-reward catalog ([coordinator/hardware/mac_models.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/hardware/mac_models.go),
`ModelMaxMemoryGB`) includes the three unambiguous identifiers below. It
excludes the M5 Ultra's disputed identifier until the conflict is resolved.
This catalog does not bypass serving authorization, model requirements or the
provider load gate. Actual model serving still needs physical validation.

| Mac | Identifier | Maximum unified memory | Base-reward memory cap |
|---|---|---:|---:|
| Mac mini, M6 | `Mac18,5` | 32 GB | 32 GB |
| Mac mini, M5 Pro | `Mac17,16` | 64 GB | 64 GB |
| Mac Studio, M5 Max | `Mac17,14` | 128 GB | 128 GB |
| Mac Studio, M5 Ultra | `Mac17,15` | 512 GB | Ineligible pending identifier confirmation |

Apple's [Mac mini identification page](https://support.apple.com/en-us/102852)
currently prints `Mac17,15` for the M5 Pro mini, while its
[Mac Studio page](https://support.apple.com/en-us/102231) prints that identifier
for the M5 Ultra Studio. An [M5 Pro mini benchmark submission](https://browser.geekbench.com/v7/cpu/425786)
reports `Mac17,16`. Confirm `hw.model` on a physical mini before relying on
its base-reward tier. `Mac17,15` remains unknown to the reward catalog so a
mini cannot inherit the Ultra's 512 GB cap; this does not block the Studio
from enrolling or serving otherwise eligible models.

## RAM tiers and catalog models

Which model loads on a given Mac is decided twice: the coordinator routes only
to boxes whose total memory is at least the catalog's `min_ram_gb`
([coordinator/registry/scheduler.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/scheduler.go), `modelFitsHardware`), and the provider
then requires, at load time, free memory of at least the model's padded weights
plus its activation reserve plus the minimum KV headroom
(`requiredToLoadGb`, [load gate](../architecture/hardware-support.md#load-gate-modelloadadmission)).
The table applies the provider's rule to the live catalog as recorded on
2026-08-30 ([`../reports/2026-08-30-activation-floor-measurements.md`](../reports/2026-08-30-activation-floor-measurements.md),
"Live catalog"); `min_ram_gb` and `size_gb` are catalog data, not code, so
re-read them from `darkbloom models catalog` before relying on a row.

| Catalog id | Catalog `min_ram_gb` | Weights `size_gb` | Activation reserve | Provider needs free at load (GiB) | Smallest Mac where an idle box passes the provider gate |
|---|---|---|---|---|---|
| `gpt-oss-20b` | 24 | 12.1 | measured floor | 18.0 | 24 GB (tight) |
| `gemma-4-26b-qat-4bit` | 36 | 15.6 | default | 23.9 | 32 GB |
| `qwen3-vl-30b-a3b-instruct` | 32 | 18.3 | default | 27.0 | 32 GB (tight) |
| `qwen3.5-35b-a3b` | 36 | 20.9 | default | 29.9 | 36 GB |
| `qwen3.6-35b-a3b-vl-mtp-mxfp8` | 32 | 21.3 | default | 30.3 | 36 GB — does **not** load on a 32 GB Mac despite the catalog tier |
| `gemma-4-26b` (8bit) | 36 | 28.0 | default | 37.8 | 48 GB — does **not** load on a 36 GB Mac despite the catalog tier |
| `gemma-4-26b-8bit` | 64 | 28.0 | default | 37.8 | 48 GB |

How each column is computed: weights are the catalog `size_gb` padded by
`memoryOverheadFactor`; the activation reserve is
`UnifiedMemoryCap.defaultActivationReserveBytes`, or the model's entry in
`measuredActivationFloorsBytes` where one exists (today only `gpt-oss-20b`);
the load also needs `minimumLoadKVBytes` of KV headroom. The values of those
constants are in [`../architecture/hardware-support.md#constants`](../architecture/hardware-support.md#constants)
and the formulas in [Cap and reserves](../architecture/hardware-support.md#cap-and-reserves-unifiedmemorycap).
"Smallest Mac" assumes nothing else is loaded, the default `memory_reserve_gb`
([`cli-reference.md`](./cli-reference.md#providertoml-keys-read-by-the-cli))
and the default hard cap; "tight" means the system-available memory the gate
needs (the free-at-load figure plus the config reserve) is within 2 GiB of the
machine's total. The two rows marked **not** are the discrepancies the
2026-08-30 report recommends fixing in the catalog (re-tier
`qwen3.6-35b-a3b-vl-mtp-mxfp8` to 36; `gemma-4-26b` 8bit stays blocked at
padded weights until a provider-path residency measurement lands).

Several models can be resident at once, up to `max_model_slots`
([`cli-reference.md`](./cli-reference.md#providertoml-keys-read-by-the-cli)):
each adds its padded weights, while the activation reserve is charged once at
the largest floor in the serving set. The KV cache for concurrent requests comes
out of whatever the cap leaves after weights and activations; a model that loads
with less than `minimumLoadKVBytes` of KV headroom is unloaded again
(`provider-swift/Sources/ProviderCore/Inference/Memory/KVHeadroomProbe.swift`;
[after the load](../architecture/hardware-support.md#after-the-load)).

## Native MiMo loading quotation

For validated exact `mimo_v2`, discovery prices the strict main and ordinary
audio-sidecar full LOAD requests, not disk bytes times a generic multiplier or
steady-state residency. It retains the same activation/minimum-KV headroom and
all actual loading/post-load gates. The coordinator also keeps the raw catalog
size floor. Unsupported or stale inventory retains conservative legacy pricing.
See `provider-swift/Sources/ProviderCore/Models/MiMo/MiMoV26DiscoveryLoadFootprint.swift`
(`estimate`) and [coordinator/registry/offloaded_weights.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/offloaded_weights.go)
(`advertisedOffloadedMemoryGBLocked`). A corrected quotation does not prove
hardware serviceability or full-context operation.

## Qwen4 learned-table offload

The [Flash-Next candidate](../reference/qwen4-next-support.md)
keeps learned PLE tables SSD-backed by default, even when request prefix
caching is off, in a build that allows SSD offload. Release network serving
keeps them in memory, so the owned build is quoted with its whole artifact at
the ordinary 1.2 padding: about 69.2 GiB of other weights plus a 29–31 GiB
table, about 119 GB in all ([memory review](../reports/2026-09-17-qwen38-memory-mtp-review.md);
`provider-swift/Tests/ProviderCoreTests/Qwen4ExpMmapFootprintTests.swift`).
Release builds refuse Flash-Next unless
[`DARKBLOOM_FLASH_NEXT=1`](../reference/configuration.md#flash-next) is set.
With it, the network offers the model only where that quote fits the load budget, 90% of
memory less the 5.5 GiB activation floor and 1 GiB of KV
(`Qwen4NetworkPolicy.flashNextWithheldReason`,
`AutopilotBuildEligibility.fitsLoadBudget`):

| Unified memory | Load budget | Flash-Next on the release network, switched on |
|---|---|---|
| 96 GB, 128 GB (Max) | 79.9 GB, 108.7 GB | Not offered; the start says why |
| 192 GB, 256 GB, 512 GB (Ultra) | 166.3 GB, 223.9 GB, 454.3 GB | Offered, table in memory |

Switched on, release builds still require an Ultra with at least 192 GB and a fitting resident
quote for local serving, network serving and benchmarks. A skipped model does
not prevent a mixed selection from serving its other eligible models.
[Qwen4-35B-A3B](../reference/qwen4-35b-a3b-support.md#n-gram-table-residency-and-memory)
keeps its 12,800,286,720-byte n-gram table resident by default (35,215,477,491
bytes of weights, quoted with the ordinary allowance) and takes SSD rows as an
option (22,415,190,771 bytes resident plus the native loading allowance); see
[n-gram residency](../reference/configuration.md#native-qwen4-n-gram-residency).
`Qwen4ExpMmapFootprint.excludedBytes` validates safetensor payload ranges before
subtracting offloaded bytes from the scanner's native-weight loading estimate
(`provider-swift/Sources/ProviderCore/Models/Qwen4ExpMmapFootprint.swift`).
Eligible native non-FP16 layouts also receive a header-derived load-copy
allowance through `Qwen4ExpLoadFootprint.estimate`; all vision and MTP weights
remain counted. Malformed or unsupported metadata retains the conservative
padding. See the [loading bound and retirement window](../architecture/hardware-support.md#mechanism).
The coordinator applies
the separate [offload declaration gate](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/routing.md#ssd-offloaded-model-weights).

Mapped pages can still occupy reclaimable OS cache. Target KV, QSA index,
GDN/PLE state, MTP history, restore scratch and concurrent requests add live
allocations with their own owners. Arithmetic weight fit is not hardware
qualification: retaining native multimodal support and listing full native
context does not establish full-window operation on 128 GiB hardware. Existing catalog minimum RAM,
runtime headroom and actual capacity gates remain in force.

## Gemma QAT assistant footprint and availability

The v0.9.1 provider source defaults exact `gemma-4-26b-qat-4bit` to automatic
MTP and encrypted paged SSD prefix caching. Gemma 8-bit retains its existing
opt-in behavior. The dated RAM table above describes target loading; it does
not certify space for a concurrently staged assistant replacement.

| Resource or phase | Operator impact | Source |
|---|---|---|
| Assistant download | The pinned catalog assistant adds 236,127,665 bytes (about 236 MB) of files beside the target and SSD cache. This is artifact size, not a promise of loaded memory use; future catalog revisions may differ | [Pinned assistant file sizes](../reports/evidence/2026-09-08-gemma-qat-defaults/hf-assistant-identity-verification.json); `provider-swift/Sources/ProviderCore/SpecDec/SpecDecResolver.swift` (`SpecDecResolver`) |
| Replacement memory | Before preparation, reserve the assistant's resident-byte estimate plus the minimum serviceable KV grant (1 GiB) while the old engine remains resident. Existing activation/headroom reserves remain enforced; shared target weights are retained and counted once. Insufficient memory defers the optional upgrade without evicting a serving model | `provider-swift/Sources/ProviderCore/ProviderLoop+MTPUpgrade.swift` (`prepareMTPUpgrade`); `provider-swift/Sources/ProviderCore/Inference/Memory/EngineV2Reslice.swift` (`EngineV2KVSizing.minimumServiceableGrantBytes`); `provider-swift/Sources/ProviderCore/Inference/MTP/MTPStagingReservations.swift` (`extraBytes`) |
| Download, verification and preparation | The original engine continues serving. Missing or invalid artifacts and preparation failures preserve target-only serving | `provider-swift/Sources/ProviderCore/SpecDec/SpecDecArtifactFunnel.swift` (`prepare`); `provider-swift/Sources/ProviderCore/Models/ModelIdleUpgrade.swift` (`run`) |
| Prepared-engine activation | Network serving continues through the configured rollout jitter, then new admissions for this model close until accepted work finishes and the engine swaps. Other models remain eligible. Only me (`--local`) skips fleet jitter; new acquisitions during either model drain can receive transient 503. Timeout/cancellation discards the candidate and reopens the original engine without force-cancelling accepted work | [Drain bounds, controls and failure behavior](../architecture/inference.md#multi-token-prediction); [`update_jitter_seconds`](cli-reference.md#providertoml-keys-read-by-the-cli) |

Jitter spreads independent network-provider upgrades; it does not reserve spare
fleet capacity or guarantee another provider remains available. Explicit MTP
off/kill controls preserve target-only decoding; the cache disable is separate.
See [exact model defaults](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/consumer/models.md#gemma-4-26b-qat-runtime-defaults).

## Nemotron embedded assistant memory

Nemotron 3.5 Lightning retains native convolution/KV dtypes and FP32 persistent
Mamba SSM state. Embedded MTP adds request-local assistant KV/history plus
speculative target-state reservations; file size alone is not an admission
estimate. `NemotronH35MTPAssistant.requestStateBytesPerToken` conservatively
charges assistant pages/history, and ordinary runtime memory gates remain in force
(`libs/mlx-swift-lm/Libraries/MLXLLM/Models/NemotronH35MTP.swift`). Complete prefix
checkpoints preserve immutable trusted history and restore independent assistant
state. Captured verification and adaptive depth do not imply a qualified device tier.
See [engine MTP constraints](../architecture/inference.md#multi-token-prediction).
Ordinary fixed-state engines can reduce their reported concurrency to preserve
useful KV space rather than reserve every possible future workspace. See
[per-slot memory admission](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/scheduling.md#token-budget-admission-per-slot);
the reduction does not lower the load, activation or operating-system reserves.

Explicit multi-request Lightning widths are restricted to plain text pipeline;
installed defaults and memory reserves are unchanged. See the [cluster lane
selection boundary](../architecture/inference.md#context) and
`DistributedInstalledPlan.laneAdapters` in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/DistributedInstalledPlan.swift`.

## Disk for the SSD prefix cache

| Rule | Where it is specified | Code |
|---|---|---|
| Location | [`../reference/ssd-kv-cache.md#paths`](../reference/ssd-kv-cache.md#paths) | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCacheFactory.swift` |
| Box-wide budget (`ssdDiskBudgetBytes`, based on currently available space), the `DARKBLOOM_PREFIX_CACHE_DISK_GB` override, LRU eviction | [`../reference/ssd-kv-cache.md#size-and-eviction-rules`](../reference/ssd-kv-cache.md#size-and-eviction-rules) | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy.swift` (`ssdDiskBudgetBytes`) |
| Low-disk write stop (`lowDiskFloorBytes`; reads continue) and the daily write cap (`defaultMaxWriteBytesPerDay`) | [`../reference/ssd-kv-cache.md#size-and-eviction-rules`](../reference/ssd-kv-cache.md#size-and-eviction-rules) | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` |
| When it is used at all | [Per-family layouts and reuse gates](../reference/ssd-kv-cache.md#per-family-reuse-capability); [model defaults and resident retention](../architecture/prefix-cache.md#invariants) | [`../architecture/prefix-cache.md`](../architecture/prefix-cache.md) |

## Storage

Model discovery and downloads share the [resolved Hugging Face hub cache](../reference/configuration.md#model-cache-location)
(`ModelScanner.resolveCache`, `provider-swift/Sources/ProviderCoreFoundation/ModelScanner+CacheDirectory.swift`).
Use [`darkbloom models location`](cli-reference.md#darkbloom-models-location) to inspect
or choose an existing directory, including one on an external volume. Empty
directories are valid for future downloads; the command never moves existing
weights. `--check` lists discovered MLX model IDs without claiming integrity or
network eligibility. Existing providers keep their legacy cache until a location
is explicitly saved; ambient Hugging Face/XDG variables never override it.
`--from-env` is an explicit one-time import that pins the resolved directory.

After saving a location, use `darkbloom restart` (or `darkbloom start` if stopped)
to apply it. Mount external volumes first; a missing selected cache does not fall
back to another directory. No automatic weight movement or restart occurs.

Plan disk space per model from the catalog output of `darkbloom models catalog`.
Logs and telemetry are small; the bundle plus `mlx.metallib` is roughly 200 MB.

## Network

| Direction | Requirement |
|-----------|-------------|
| Outbound | `wss://api.darkbloom.dev/ws/provider` and `https://api.darkbloom.dev` on port 443 |
| Inbound | None for normal provider operation |
| Local | Optional: `darkbloom start --local` or `--local-endpoint` binds a loopback/tailnet address |

Persistent WebSocket idle bandwidth is low (heartbeat every 5 seconds by
default).

## Thermal and power

| Behaviour | Code |
|---|---|
| The daemon prevents system sleep while serving | `provider-swift/Sources/ProviderCore/Service/ProcessLifecycle.swift` (`preventSystemSleep`) |
| Thermal state (`nominal`, `fair`, `serious`, `critical`) is sampled from `ProcessInfo.thermalState`, sent to the coordinator as `thermal_state`, and written to the daemon state file read by `darkbloom status` | `provider-swift/Sources/ProviderCore/Hardware/SystemMetrics.swift`, `provider-swift/Sources/ProviderCore/Protocol/Types.swift`, `provider-swift/Sources/ProviderCore/Service/DaemonStateFile.swift` |
| Optional experimental fan control (Macs with a fan and a validated GPU sensor) | [`fan-control.md`](./fan-control.md) |

## Flint validation scope

The [native Flint implementation](../architecture/inference.md#native-flint)
accepts the official text-only artifact; physical verification currently targets
one Apple M5 Max with 128 GiB RAM.

| Contract or evidence | Scope | Source |
|---|---|---|
| Memory admission | No new minimum RAM tier or concurrency guarantee; full/sliding accounting remains in force | `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+ModelAdapter.swift`, `ProductionModelAdapter`; [memory model](../architecture/hardware-support.md#flint-memory-admission) |
| Context | Artifact context bound is retained; full 262,144-token qualification remains outstanding | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Flint/FlintConfiguration.swift`, `FlintConfiguration` |
| Precision | Official package uses native BF16 KV; live and checkpoint selections must be native | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVQuantizationPolicy.swift`, `resolve` |
| NAX dispatch | Captured official INT4 layers 0–2 and head execute dense `affine_qmm_t_nax` and routed `affine_gather_qmm_rhs_nax_nt`; FP32 head uses a portable fallback. This establishes those operators' execution, not a whole-model speedup | SDK `FlintCaptureTests`; [validation procedure](../developer/test.md#flint-native-validation) |
| NAX comparison | `MLX_METAL_NO_NAX` is a build-time definition; `MLX_ENABLE_TF32` is a process-start precision control. Initial numerical checks use `MLX_ENABLE_TF32=0` without changing fleet defaults | `libs/mlx-swift/Source/Cmlx/mlx/mlx/backend/metal/device.cpp` |
| Performance | New measurements of the prefill output optimization are pending. The 2× M3 Ultra prefill and 400 decode tok/s targets are not met | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Flint/Flint+PrefillOutput.swift`, `cbv2Prefill`; [measurement requirements](../developer/test.md#flint-native-validation) |

Existing system swap is distinct from swap growth during a measured run.
Earlier throughput samples precede the current optimization and were taken with
another inference service present; they do not qualify this revision.

## Related

- [`../architecture/hardware-support.md`](../architecture/hardware-support.md) — the memory constants, cap formulas and load gate
- [`../architecture/inference.md`](../architecture/inference.md) — supported model families
- [`../reference/ssd-kv-cache.md`](../reference/ssd-kv-cache.md) — SSD cache paths, budget and knobs
- [`../reference/configuration.md`](../reference/configuration.md) — every `DARKBLOOM_*` variable
- [`cli-reference.md`](./cli-reference.md) — `provider.toml` keys and their defaults
- [../consumer/models.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/consumer/models.md) — the model catalog as consumers see it

## GLM cluster still-image candidate

The private GLM cluster image slice adds rank-0 vision weights and bounded media
workspace to the text pair's load/request requirements. It does not establish a
new RAM tier or qualified catalog modality. Only bounded still PNG input is
implemented; video remains unqualified and audio is refused. See
[cluster image execution](../architecture/inference.md#bounded-glm-cluster-still-images)
and [its memory quotation](../architecture/hardware-support.md#glm-cluster-image-accounting).

## GPT-OSS cluster concurrency

The GPT-OSS text pipeline can be explicitly configured for 2...8 native decode
lanes, with separate demand-grown histories. Every lane needs its full admitted
request allowance plus shared batch workspace; adding a lane is refused if
host or allocator capacity cannot cover it. The default remains one lane.
Device-specific full-artifact correctness and throughput qualify a wider setup;
see [the accounting contract](../architecture/hardware-support.md#context) and
[owner checks](../developer/test.md#gpt-oss-batch-owner-checks).
Explicit Lightning stage-batch widths retain the single-request installed
default. Full-artifact output, retirement and memory qualification are
separate from the tiny model's raw output/state checks. See [cluster inference](../architecture/inference.md#context)
and `NemotronH35Model.cbv2BatchedStageResidual` in
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Nemotron35BatchDecode.swift`.

## MiMo cluster history storage

MiMo's supported text pipeline, compact, speculative and phase modes use
request-owned pages. Only the plain pipeline admits multiple native lanes;
other modes retain their single-request schedules. Pages grow with forwarded
rows, while admission keeps the full request and transfer allowances. This
does not reduce the model's RAM requirement or establish a new qualified
hardware tier. See [MiMo history ownership](../architecture/inference.md#mimo-plain-pipeline-independent-histories)
and [its admission bounds](../architecture/hardware-support.md#context).

Qwen27 cluster media also reserves provider-host memory independently of each
rank's native LOAD and request quotation. The shared host ledger charges bounded
encoded wire copies before decoding, then source rasters, prepared patches and
position arrays before preprocessing. Video uses the processor's conservative
pre-decode patch ceiling rather than the final claimed prompt length. Cancellation
waits for the producer to finish before refunding preprocessing; encoded memory
remains charged until submission and native retirement both finish. A second
listener generation cannot reuse a separate private ledger to bypass this cap.
See `provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedQwenMediaHostMemory.swift`
and `provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedMediaHostBudget.swift`.

GLM-5.3-Flash tensor-parallel media charges the same host ledger before the
leader decodes anything: the single-Mac product's preparation price without
the vision tower (each image from its header, each video from its container,
or the processor's ceilings), plus the encoded bytes and their envelope. It is
held until the preparation's buffers are gone. Rank 0 separately charges every
image's decoded source raster from the size its header states, and keeps a
cancelled or withdrawn request's media charge until its preparation stopped.
See `provider-swift/Sources/ProviderCore/Inference/Distributed/Requests/DistributedGLMMediaHostMemory.swift`.
