# Model registry format

> Last updated: 2026-12-16

Exact shapes for everything the model registry stores or accepts: the
`manifest.json` a publisher uploads to R2, the registration and admin requests,
the stored rows, alias rules, and the public catalog responses. Every table
cites the code that defines or validates the field. How the pieces fit together
is explained in [`../architecture/model-registry.md`](../architecture/model-registry.md);
the operator procedure is [`../operations/model-migration.md`](../operations/model-migration.md).

## Manifest (`manifest.json`)

Produced by `darkbloom-publish hash` (`provider-swift/Sources/darkbloom-publish/HashCommand.swift`
→ `ManifestBuilder.build` in `provider-swift/Sources/ProviderCoreFoundation/ManifestBuilder.swift`);
decoded on the coordinator as `store.ModelManifest` ([coordinator/store/interface.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/store/interface.go))
and validated by `ValidateModelManifest` ([coordinator/internal/api/catalog/registration/registry_validation.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/api/catalog/registration/registry_validation.go)).

| Field | Type | Constraint (coordinator) | Notes |
|---|---|---|---|
| `schema_version` | integer | must be `1` | `ManifestBuilder.schemaVersion = 1` |
| `model_id` | string | equals the registration `model_id` | `A-Z a-z 0-9 . _ - /`; no leading `/`; no `..` (`validRegistryIdentifier(_, true)`) |
| `version` | string | equals the registration `version` | same charset without `/` (`validRegistryIdentifier(_, false)`); e.g. `2026-05-23-r1` |
| `r2_prefix` | string | equals `modelR2Prefix(model_id, version)` | see [R2 layout](#r2-layout) |
| `aggregate_sha256` | string | 64 lowercase hex; equals the recomputed aggregate | `isLowerSHA256Hex`, `AggregateManifestFileHashes` |
| `total_size_bytes` | integer | ≥ 0; equals the sum of `files[].size_bytes` | |
| `file_count` | integer | equals `len(files)`; `files` non-empty | |
| `files` | array of `ManifestFile` | paths unique (case-insensitive) | |
| `created_at` | string (ISO 8601) | not validated | written by the builder |

### `ManifestFile`

| Field | Type | Constraint | Notes |
|---|---|---|---|
| `path` | string | relative, `/`-separated, no empty/`.`/`..` segments, no `\` | `validManifestRelativePath` |
| `size_bytes` | integer | ≥ 0; must equal the CDN `Content-Length` at registration | `verifyManifestFileHEAD` |
| `sha256` | string | 64 lowercase hex | `isLowerSHA256Hex` |
| `role` | string | closed set below | assigned by `ModelScanner.roleFor` (`provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift`); not validated by the coordinator |

`role` values: `weight` (`*.safetensors`, `*.npz`, `*.bin`), `index`
(`model.safetensors.index.json`), `tokenizer` (`tokenizer.json`,
`tokenizer_config.json`, `tokenizer.model`, `special_tokens_map.json`,
`added_tokens.json`, `vocab.json`, `merges.txt`), `config` (`config.json`,
`generation_config.json`, `quantize_config.json`), `template`
(`chat_template.jinja`, `chat_template.json`), `preprocessor`
(`preprocessor_config.json`, `processor_config.json`,
`video_preprocessor_config.json`), `other`.

A `template` file is verified and loaded as published. The provider renames the
`string` filter of a Qwen, Bonsai, MiMo, GLM or GPT-OSS template in memory at
load, so a request can ask for
[Transformers' tool JSON](../architecture/inference.md#tool-json-as-transformers-renders-it)
(`provider-swift/Sources/ProviderCoreFoundation/HFTemplateFilters.swift`); the
file, its hash and the prompt contract stay the same.

A `qwen4_moe` (Qwen4-35B-A3B) artifact must carry `tokenizer.json` and
`chat_template.jinja` at its root: its upstream tokenizer is remote code, and
discovery skips a snapshot without them
(`provider-swift/Sources/ProviderCore/Inference/Prompting/Qwen4CompatTokenizer.swift`).
Its scan quote follows the n-gram residency the SDK loads it with; only SSD
rows report `ssd_offloaded_weight_bytes`
([Qwen4-35B-A3B support](qwen4-35b-a3b-support.md#n-gram-table-residency-and-memory)).

### Raw GLM discovery quotation

`GLM5NextDiscoveryLoadFootprint.estimate` in
`provider-swift/Sources/ProviderCoreFoundation/GLM5NextDiscoveryLoadFootprint.swift`
prices exact `glm5_next` affine-Q4 metadata without constructing native arrays
or hashing payloads. `ModelScanner.glm5NextLoadEstimate` in
`provider-swift/Sources/ProviderCore/Models/ModelScanner+GLM5Next.swift` supplies
the existing bounded header reader and flat regular-file inventory.

| Term | Bytes counted |
|---|---|
| `disk` | All integrity files in the raw snapshot, including every weight shard and non-weight file |
| Native copies | `2 * largestTensor + largestExpertBank + 2 * visionBytes + (257 << 20)` |
| Tokenizer allowance | `max(64 << 20, 8 * allNonWeightBytes)` |
| Residual (`residualAllowanceBytes`) | `max(1 << 30, ceil(disk / 32))` |
| Full LOAD | `disk + nativeCopies + tokenizerAllowance + residual` |
| `native_load_transient_bytes` | Native copies, tokenizer allowance and residual, **above** raw `disk` (no disk × 1.2) |

The managed loader copies one bounded tensor or expert bank at a time, so the
generic disk × 1.2 padding over-counted GLM. On the staged 122-shard Q4
artifact, MLX active memory after the target load equalled the text and vision
payload, 177,510,375,672 bytes. The MLX peak through a 512-token prefill was
180.89 GB, at most 3.38 GB above residency and below the native copies alone.
For the retained 43-header profile the full LOAD is 192,045,833,503 bytes
(178.86 GiB), not 222,714,752,471 bytes (207.42 GiB). With the default
activation and minimum-KV headroom it fits a 256 GiB Mac's 90% cap.
`GLM5NextLoadQuotation` (`GLM5NextLoadAdmission.swift`) prices the managed load
with the same formula from the selected manifest.

All MTP weights remain in `disk`; expert banks include every stored expert,
not the active-expert count. Integer arithmetic is checked through the signed
wire range. Missing, malformed, non-Q4, unknown-role, nested-integrity or incomplete
inventories are omitted from GLM discovery, not given a loadable generic quote.
This footprint is not the native loader's complete architecture validation or
a model-support grant.

Metadata-only directories such as `.cache/` and `_provenance/` are permitted
without adding their receipts to model bytes. The descriptor-relative scan
checks every entry, including hidden entries, and rejects symlinks, special
files and any nested filename classified as integrity-relevant by
`ModelScanner.isIntegrityFile`. It allows at most 4,096 total entries and eight
directory levels; ignored metadata is bounded to 32 MiB per file and 64 MiB in
aggregate. These directories are inspected read-only and are never deleted.

Only the tokenizer shipped in the weight snapshot is priced. The provider has no
separate-tokenizer composition path, and the local selection refuses a
`tokenizer` field, so the raw declaration never covers another tokenizer. Actual source
identity, complete native inventory, reservation and post-load guards remain
the managed loader's responsibility. This changes neither manifest publication
nor catalog activation. The [memory policy](../architecture/hardware-support.md#load-gate-modelloadadmission)
retains separate OS, activation and KV reserves.

### Aggregate hash

MiMo checkpoints (`config.json` declares `model_type: "mimo_v2"`) also include
root `conversion_manifest.json` or `artifact-provenance.json` when present.
These are required by the native MiMo loader and retain role `other`.
`ModelScanner.modelSpecificIntegrityFileNames` and `collectWeightFiles` in
`provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift` use the same
model-specific list for local attestation and publish-manifest generation.
Nested unrelated receipts and other model families do not gain these entries;
their existing file-list policy is unchanged. Config inspection is bounded to
one MiB and regular files, including ordinary HF blob symlinks. This file-list
selection does not validate receipt contents or qualify the model for serving.

Inkling 2 Mini (`inkling2_loop`) needs no model-specific entry: every file its
load path reads is already selected, including its separate DSpark drafter
`mtp.safetensors` (a weight, though its target index omits it) and
`tiktoken/tokenizer.model` (by basename, through the recursive walk). Its
`hf_quant_config.json` is not read and not selected; a loader that starts
reading it must add it here and in the platform's manifest spec in the same
change. Its media advertisement is still images only
(`ModelMediaPolicy.advertisesVideo`), and its template self-check renders no
video part (`TemplateRenderCheck.renderOK`); see the
[contract reference](inkling2-mini-support.md).

`aggregate_sha256` = hex(SHA-256(concat(raw 32-byte digest of each file, files
sorted by `path` ascending))). Implemented identically in
`AggregateManifestFileHashes` ([coordinator/internal/api/catalog/registration/registry_validation.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/internal/api/catalog/registration/registry_validation.go)),
`ManifestBuilder.build`, and `WeightHasher.hashFilesWithRelativeKey`
(`provider-swift/Sources/ProviderCoreFoundation/WeightHasher.swift`), which the
provider runs after download. The same value is the catalog `weight_hash`. On
macOS each file is read uncached, with a reader thread one chunk ahead of the
hash (`provider-swift/Sources/ProviderCoreFoundation/OverlappedFileDigest.swift`),
and the read then drops the file's pages from the file cache
(`provider-swift/Sources/ProviderCoreFoundation/PageCache.swift`), so a verified
download does not stay resident beside the model it is loaded into.
`ManifestBuilder` (`darkbloom-publish`) reads each file in 64 KiB chunks, each
in its own autorelease pool on macOS
(`provider-swift/Sources/ProviderCoreFoundation/FileHandle+DrainedRead.swift`),
so a publish holds one chunk for each file it hashes, not the files.

### R2 layout

| Item | Value | Code |
|---|---|---|
| Bucket | `darkbloom-models` (`R2_BUCKET` override) | `scripts/publish-model.sh` |
| S3 endpoint for uploads | `https://<R2_ACCOUNT_ID>.r2.cloudflarestorage.com` | `scripts/publish-model.sh` |
| Object prefix | `v2/<slug>--<first 12 hex of sha256(model_id)>/<version>` | `modelR2Prefix`, `readableModelSlug` (Go); `ManifestBuilder.safeModelID` (Swift) |
| `<slug>` | `model_id` with every character outside `A-Z a-z 0-9 . _ -` (including `/`) replaced by `-`, leading/trailing `-` trimmed; `model` if empty | same |
| Objects under the prefix | every `files[].path`, plus `manifest.json` (uploaded last) | `scripts/publish-model.sh` |
| Public CDN | `https://models.darkbloom.ai` | `defaultModelRegistryCDNBaseURL` ([coordinator/api/catalog/](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/catalog)); `ModelDownloader.defaultR2CDNURL` (`provider-swift/Sources/ProviderCore/Models/ModelDownloader.swift`) |
| CDN override | coordinator `MODEL_REGISTRY_CDN_BASE_URL`; provider `DARKBLOOM_R2_CDN_URL`, read only by a debug build (a release build downloads from its build's CDN) | `registryCDNBaseURL`; `ModelDownloader.init`, `LocationOverride.modelCDN` |

Example: `mlx-community/gemma-4-26B-A4B-it-qat-4bit` at version `2026-05-23-r1`
→ `v2/mlx-community-gemma-4-26B-A4B-it-qat-4bit--<12hex>/2026-05-23-r1/manifest.json`.

## Registration

`POST /v1/admin/models/register` — `HandleRegisterModel`
([coordinator/api/catalog/](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/catalog)). Publishing-key auth
([below](#authentication)). Unknown JSON fields are rejected
(`DisallowUnknownFields`).

| Field | Type | Required | Validation (`ValidateRegisterModelRequest`) |
|---|---|---|---|
| `model_id` | string | yes | registry identifier charset, `/` allowed; must not equal an existing alias (409) |
| `version` | string | yes | registry identifier charset, no `/` |
| `display_name` | string | no | defaults to `model_id` |
| `family` | string | no | stored as given (may be empty) |
| `architecture` | string | no | stored as given |
| `quantization` | string | yes | non-empty |
| `max_context_length` | integer | yes | > 0 |
| `max_output_length` | integer | yes | > 0 |
| `min_ram_gb` | integer | yes | > 0 |
| `capabilities` | array of string | no | free-form OpenRouter-style feature names (`tools`, `reasoning`, …) |
| `required_provider_capabilities` | array of string | no | each must be `apple_m5`, `mlx_nax` or `glm5_next_v1`, trimmed, unique (`ValidateRequiredProviderCapabilities`); `model_revisions_v1` and `cache_policy_v1` are protocol capabilities, never catalog requirements (a build serving alone reports both, a pair member `cache_policy_v1`); `EigenLabs/Qwen3.8-27B-4bit` must list `apple_m5` and `mlx_nax`. The provider and platform also require `apple_m5`, `mlx_nax` and `glm5_next_v1` for `glm-5.3-flash` whatever the row lists (`ModelRuntimeRequirements.glm5NextRequiredCapabilities`), and network serving of Muse Glimmer (`muse-glimmer-30b`, `nvidia/Muse-Glimmer-30B-NVFP4`, `EigenLabs/Muse-Glimmer-30B-NVFP4`) still requires `apple_m5`, `mlx_nax` and `muse_glimmer_v1` (`MuseGlimmerHardwareRequirement`, M5 Ultra ≥ 96 GiB). Local-only catalog rows (`metadata.local_only == true`, opted into by clients via `GET /v1/models/catalog?include_local_only=1`) use the separate non-wire `MuseGlimmerLocalHardwareRequirement` (Apple Silicon ≥ 48 GiB) and never claim `muse_glimmer_v1` |
| `description` | string | no | |
| `runtime_parameters` | object | no | merged into provider requests at dispatch |
| `metadata` | object | no | opaque; see [metadata keys](#metadata-keys) |
| `promote` | boolean | no | activate this version immediately |
| `input_price` | integer | yes | > 0, micro-USD per 1M tokens |
| `output_price` | integer | yes | > 0, micro-USD per 1M tokens |
| `cache_read_price` | integer | no | `0 ≤ v ≤ input_price`, micro-USD per 1M tokens, for prompt tokens served from a provider's prefix cache (OpenRouter `input_cache_read`). Omitted = unset: billing derives half the input price (`payments.DefaultCacheReadPrice`). Registration always rewrites the platform price row, so omitting it also clears a rate set earlier for this model |

Server-side sequence, in order; any failure before step 5 persists nothing:

1. Alias-collision guard: `GetModelAlias(model_id)` found → `409`.
2. `GET <cdn>/<r2_prefix>/manifest.json` (30 s timeout, 10 MiB limit) →
   `400 failed to fetch manifest` on any non-2xx.
3. `ValidateModelManifest` (table above) → `400`.
4. `HEAD` every file with 8 workers, comparing `Content-Length` to `size_bytes`
   (`verifyManifestFiles`) → `400 manifest file verification failed`.
5. `SetModelVersion` writes the entry (`status = "beta"`), version
   (`status = "ready"`, `uploaded_by` = key name), and file rows in one
   transaction.
6. `SetModelPrice(store.ModelPrice{AccountID: "platform", Model: model_id, InputPrice, OutputPrice, CacheReadPrice})` ([coordinator/api/modelprice/price.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/modelprice/price.go) `modelprice.Input`).
7. If `promote`: `PromoteModelVersion` upserts `model_active_versions`.
8. `SyncModelCatalog()`.

Response `200`:

```json
{
  "status": "registered",
  "model": { "...ModelRegistryEntry..." },
  "version": { "...ModelVersion..." },
  "files": 12,
  "input_price": 15000,
  "output_price": 70000,
  "cache_read_price": 7500,
  "input_usd": "$0.0150",
  "output_usd": "$0.0700",
  "cache_read_usd": "$0.0075"
}
```

`cache_read_price` is the effective rate (the stored value, or the derived
default when the request set none); the `*_usd` strings are USD per 1M tokens
(`registerModelResponse`, `types.ModelPriceQuote`).

## Nemotron Super

The provider serves one Nemotron Super registration natively; its discovery and
slot are explained in the [registry](../architecture/model-registry.md#nemotron-super-discovery)
and [inference](../architecture/inference.md#managed-nemotron-super-slot) architecture.

| Field | Value | Code |
|---|---|---|
| `model_id` | `nvidia-nemotron-3.5-super` (exact; no alias or other id is served) | `NemotronSuperServingPolicy.modelID` (`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/NemotronSuperServingPolicy.swift`) |
| `version` | `2026-10-20-nvfp4-r2` | registration input |
| Artifact | The complete NVIDIA NVFP4 checkpoint (revision `7d4bc747b6bdc2cff64c58d65da0d08dd9caa25c`): 88 shards, the embedded MTP head in shard 88, plus the integrity files `ModelScanner.collectWeightFiles` selects. Published to R2 with `scripts/publish-model.sh` and mirrored byte for byte as the `hugging_face_artifact` `EigenLabs/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-NVFP4` at revision `0e854f634f26f0cc342a32857c38b81c57207cea`, downloaded first with per-file R2 fallback | `NemotronSuperCheckpointPin` (`libs/mlx-swift-lm/Libraries/MLXVLM/Models/NemotronSuperCheckpointPin.swift`) |
| `config.json` SHA-256 | `35189a8038d1b1f934e58cba50eb7e97b42a4da569424e35b9fd1048058bc7ea`, `model_type` `nemotron_h_omni` | `NemotronSuperServingPolicy.configSHA256` |
| `model.safetensors.index.json` SHA-256 | `c368acdbcfe882236af1ec79df4a1fb6127e6ed9f742d59c01c21fe96ddc2741` | `NemotronSuperCheckpointPin.index` |
| `chat_template.jinja` SHA-256 | `1369e90b19976f99ce2070eb21ade8fcb4af640f008e14e82af5c5e89a9cc816` | `NemotronSuperPromptContract.templateSHA256` |
| `quantization` | `nvfp4` (the scanner reports it) | `ModelScanner.parseModelInfo` |
| `max_context_length` | `262144`, the whole verified context the slot serves (see the [managed slot](../architecture/inference.md#managed-nemotron-super-slot)) | `NemotronSuperServingPolicy.contextTokens`, `NemotronSuperServingPolicy.maximumContextTokens` |
| `max_output_length` | at most the context minus the prompt; omitted `max_tokens` defaults to `4096` | `ProviderLoop.schedulerDefaultMaxTokens` |
| `min_ram_gb` | `128`; Super's own load gate admits a 128 GB Mac from 85.6 GiB available, the narrowest configuration ([hardware support](../architecture/hardware-support.md#context)), which is emulated but not yet measured on a physical 128 GB Mac; only 256 GB is measured | `NemotronSuperLoadFit.minimumAvailableBytes` |
| `required_provider_capabilities` | `["apple_m5"]`; with `min_ram_gb` it limits the model to M5 Max (128 GB) and M5 Ultra; the coordinator honors `apple_m5` only for an attested M5 chip family | registration input; `ProviderRuntimeCapability.appleM5` (`provider-swift/Sources/ProviderCore/Models/ModelRuntimeRequirements.swift`) |
| Input | text with tools, reasoning and `response_format`; JPEG and PNG images as `data:` URIs (up to 16 per request, 13312 patches per image), or one MP4 or QuickTime video as the request's only media (`data:video/mp4;base64,` or `data:video/quicktime;base64,`; 2 frames per second, at most 256, coded frames of at most 8,847,360 pixels (`4096 * 2160`, in any shape), frame grids up to 1,088 patches); media requests refuse tools and `response_format` and are served target-only on the speculating owner | `ModelMediaPolicy.advertisesMedia`, `NemotronSuperSlotOwner.chatEngine`, `NemotronSuperLocalImageBinding.parseEncodedBody`, `NemotronSuperServingPolicy.maximumVideoFramePixels`, `NemotronSuperServingPolicy.maximumVideoGridPatches` |

Providers without this policy drop the artifact at scan, advertisement and
prefetch publication, but the downloader has no architecture gate: a provider
of an earlier release that receives it as a desired build downloads the
weights before refusing to advertise them.

## Hugging Face download artifact

`VerifiedModelArtifacts` captures regular-file bytes for `config.json`,
`tokenizer.json`, `tokenizer_config.json`, `chat_template.jinja` and
`preprocessor_config.json`, including files reached through snapshot symlinks.
The per-file limit is 64 MiB and `config.json` is required. The capture records
SHA-256 per file and hashes the filename-sorted manifest, encoded as one
filename, tab, lowercase hex digest and newline per record. The serving
tokenizer uses the captured bytes. Enforced loads compare the snapshot files
with the capture again before publishing the model slot.

`registerModelRequest.hugging_face_artifact` is an optional object stored on
`model_versions.hugging_face_artifact` (nullable JSONB) and emitted on each
public catalog model by `catalogModelFromRegistryRecord`. Its fields are
validated by `HuggingFaceArtifact.Validate` in
[coordinator/store/hugging_face_artifact.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/store/hugging_face_artifact.go):

| Field | Rule |
|---|---|
| `repo_id` | `owner/repository`, at most 192 bytes; repository components use ASCII letters, digits, `_`, `-`, `.` and start with a letter, digit, or `_`; no `..` |
| `revision` | Full 40-character lowercase hexadecimal HF commit SHA; branches and tags are rejected |
| `path_prefix` | Optional directory relative to the repository root, at most 1024 bytes; same component rules; no empty or traversal components |

Example registration field (substitute the commit of your published artifact):

```json
"hugging_face_artifact": {
  "repo_id": "EigenLabs/your-model",
  "revision": "0123456789abcdef0123456789abcdef01234567",
  "path_prefix": "mlx"
}
```

The artifact is independent of `metadata.hugging_face_id`, which identifies the
upstream model for feeds. Use a public, ungated repository whose files match the
registered manifest, including any modified templates and configs. Provider
requests carry no HF credentials. Missing, gated, unavailable, or mismatched
files fall back to R2 individually. HF gets one attempt with a 30-second idle
request timeout; R2 retains the existing three-attempt policy. Every accepted
file must pass size and SHA-256 checks, then the complete snapshot must pass the
aggregate hash (`provider-swift/Sources/ProviderCore/Models/ModelDownloader+Sources.swift`,
`downloadManifestFileWithResume`). No speed comparison or automatic source race
is performed. The manifest and checksum authority remain the coordinator/R2.

Omitting the field or sending `null` on re-registration clears the source for
that version. Existing entries and older providers continue using R2. Adding or
clearing it on an existing version uses the normal registration endpoint;
production registration still requires approval.
The metadata-preserving `publish-revision` action has a different retry contract:
an existing version retains its stored source, including R2-only, regardless of
an omitted or different valid locator in the retry. It does not undo an explicit
source edit through normal registration (`SetExistingModelVersion` versus
`SetModelVersion` in [coordinator/store/postgres/model_registry.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/store/postgres/model_registry.go) and `memory.go`).

### Pinned assistant download artifact

`metadata.spec_dec.hugging_face_artifact` accepts the same optional
`repo_id`, immutable `revision`, and `path_prefix` fields for a separately
published MTP assistant. It is independent of the target's top-level artifact.
`SpecDecMetadata.pinnedHuggingFaceArtifact` validates it before network work;
missing or `null` preserves the existing R2-only assistant path. Malformed
locators, branches and tags make the assistant unavailable, preserving target
serving (`provider-swift/Sources/ProviderCore/SpecDec/SpecDecMetadata+HuggingFace.swift`).

An assistant prefetch has a 15-minute total deadline, with the existing
per-source idle timeout and cancellation checks. Downloads run while the
target continues serving; an expired attempt removes its private staging
files and retries later with backoff
(`provider-swift/Sources/ProviderCore/SpecDec/SpecDecResolver.swift`).

`SpecDecResolver.downloadArtifact` fetches and validates the registry manifest
against `spec_dec.manifest_sha256`, then uses the same per-file HF-first/R2
fallback helper as ordinary weights. Both sources must match that manifest's
size and SHA-256 for every file. The existing complete-artifact validation and
immutable staging publication remain required. Cancellation does not initiate
R2 fallback; existing verified local artifacts need no download
(`provider-swift/Sources/ProviderCore/SpecDec/SpecDecResolver.swift`).

The [Gemma QAT assistant catalog patch](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/operations/artifacts/gemma-qat-assistant-hugging-face.patch.json)
adds only the pinned assistant locator to a current public catalog-model JSON
object, with JSON Patch `test` operations guarding the exact target and existing
assistant identity. It is a review artifact, not an HTTP request body: the
coordinator has no generic JSON Patch endpoint. Apply it locally to the current
catalog object, then use the existing registration workflow with the resulting
metadata and all current registration fields/prices preserved. Re-registration
sets model status to `beta`; preserve or restore the intended status through
the existing status action. Validate on dev before an approved production
metadata update. This source change requires no assistant republish, target
version change, or weight replacement. Remove the optional locator to return
future downloads to R2; already verified assistant bytes remain usable.

The pinned HF files were fully streamed and hashed on 2026-09-08, and the R2
manifest was independently fetched with provider request headers. All bytes
match the existing catalog declaration:

| Artifact | Immutable identity |
|---|---|
| HF repository | `mlx-community/gemma-4-26B-A4B-it-qat-assistant-4bit` |
| HF revision | `bb94eae1b70a80dac16cbf959bb4b7d56bd1fb8c` |
| Registry manifest SHA-256 | `8b7c00b7f131345156f5f20fa9c94a895c5340f16d9331bafb9e59628bf45bf2` |
| `config.json` | 2,961 bytes; SHA-256 `0cd54ff36e53a258532c5c1433bc44b88ba758cfe9b59bb4e6eecfd5453fabcf` |
| `model.safetensors` | 236,124,704 bytes; SHA-256 `3c4d43863abbbf455ec537c726eff7abeb88bb361e3ab23ff0d2d6006f620f74` |

After rollout, a cold assistant download should fetch its pinned manifest from
R2 and both files from the exact HF revision. A failed HF file should fall back
to its declared R2 object and still verify; a failed checksum on both sources
must leave no published assistant. Inspect the provider's assistant revision
and active MTP metrics after loading; downloading alone does not prove the
assistant has been installed in a serving engine.

A registered `(model_id, version)` is immutable for R2 prefix, aggregate hash,
size, file count and file manifest. `SetModelVersion` rejects changes with
`ErrModelVersionImmutable` (HTTP 409); publish a new version instead.
Previously promoted `ready` versions remain accepted while providers converge.
`ModelRegistryRecord.ServingVersions` and its cache clone retain these records;
`RetireModelVersion` explicitly withdraws an inactive version. The active catalog
and manifest endpoints continue to describe only the desired version.

## Admin actions

`POST /v1/admin/models/{model_id}/{action}` — `HandleAdminModelRegistryAction`
([coordinator/api/catalog/](https://github.com/Layr-Labs/darkbloom-platform/tree/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/catalog)). Publishing-key auth. Every
successful action calls `SyncModelCatalog()`.

| `action` | Body | Effect | Response |
|---|---|---|---|
| `publish-revision` | `{"version":"...","hugging_face_artifact":{"repo_id":"owner/repo","revision":"<40-character SHA>","path_prefix":"optional/subdir"}}` | `handlePublishModelRevision` in [coordinator/api/catalog/model_revision_handlers.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/catalog/model_revision_handlers.go) validates the optional per-revision HF locator, verifies the R2 manifest/files, records the initial authenticated publisher, preserves original upload attribution on retries and model metadata/pricing, promotes and refreshes live desired state | `{"status":"promoted","model_id","version","aggregate_sha256"}`; 503 with `Retry-After` if promotion committed but live policy refresh or desired-state delivery to a provider failed |
| `retire-revision` | `{"version":"..."}` | `RetireModelVersion` removes an inactive revision from accepted hashes; active revision returns 409. Re-registration preserves retired status; no file deletion | `{"status":"retired","model_id","version"}`; 503 if live policy refresh or desired-state delivery failed |
| `promote` | `{"version": "..."}` | `PromoteModelVersion` — point `model_active_versions` at this version | `{"status":"promoted","model_id","version"}`; 503 with `Retry-After: 5` if promotion committed but live policy refresh or desired-state delivery failed; retry the same version |
| `status` | `{"status": "..."}` | `SetModelStatus`; value must be `beta`, `active`, `deprecated`, or `retired` | `{"status":"updated","model_id","model_status"}` |
| `runtime-parameters` | `{"runtime_parameters": {...}}` | **merge** keys into the existing object (partial update) | `{"status":"updated","model_id","runtime_parameters"}` |
| `capabilities` | `{"capabilities": [...]}` | **replace** wholesale; trimmed, de-duplicated, sorted (`normalizeCapabilities`) | `{"status":"updated","model_id","capabilities"}` |
| `deprecation` | `{"deprecation_date": "YYYY-MM-DD"}` or `{}` | set, or clear when empty/omitted | `{"status":"updated","model_id","deprecation_date"}` (+ `note` when cleared) |
| `openrouter-slug` | `{"slug": "..."}` or `{}` | set, or clear when empty/omitted | `{"status":"updated","model_id","openrouter_slug"}` |
| `hugging-face-id` | `{"hugging_face_id": "owner/repository"}` or `{}` | set, or clear when empty/omitted | `{"status":"updated","model_id","hugging_face_id"}` |

For `publish-revision`, omit `hugging_face_artifact` to select R2-only when creating
a new version. The locator is never inherited from another version; an existing
version instead retains its stored locator on retry. It is separate from upstream
`hugging_face_id` metadata. Its [pinned artifact validation](#hugging-face-download-artifact)
applies before registration or promotion. A 503 can occur after the durable
promotion and live catalog update when sending desired state to a provider fails;
an alias-store read failure also returns 503 and suppresses desired-state fan-out
until alias synchronization succeeds (`SyncModelCatalog`, `syncModelAliases` in
[coordinator/api/catalog/publication.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/catalog/publication.go)). Neither failure implies rollback. Retry with the same version and source fields. An
identical retry preserves the original `uploaded_by` and `uploaded_at`, plus the
currently stored download source. Use normal registration for deliberate source edits.
Promoting a retired revision returns 409 (`ErrModelVersionRetired`);
publish a new version to approve those bytes again.

Unknown action → `404 model action not found`.

## Provider-facing messages

Defined in [coordinator/protocol/messages.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/protocol/messages.go); full field tables in
[`protocol-messages.md`](protocol-messages.md).

| `type` | Direction | Shape |
|---|---|---|
| `desired_models` | coordinator → provider | `{"type","models":[{"model_name","desired_build","previous_build"}]}` (`DesiredModelsMessage`); only to Swift providers (`ProviderSupportsDesiredModels`, [coordinator/api/catalog/model_alias_handlers.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/catalog/model_alias_handlers.go)) |
| `prefetch_model_status` | provider → coordinator | `status` ∈ `started`, `downloading`, `verified`, `failed`; `bytes_done`, `bytes_total`, `error` |
| `models_update` | provider → coordinator | full `ModelInfo` (with `weight_hash`) for newly verified builds; merged only when the hash matches the catalog (`mergeProviderModels`, [coordinator/registry/provider_models.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/registry/provider_models.go)) |

## Authentication

`RequirePublishingAPIKey` ([coordinator/api/access/publishing.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/access/publishing.go)) guards
every `/v1/admin/models/...` endpoint on this page. Accepted, in order:

| Credential | Where | Actor recorded as |
|---|---|---|
| Publishing key | `X-Darkbloom-Publishing-Key: <key>` or `Authorization: Bearer <key>` | key `name` from `publishing_api_keys` |
| Bootstrap key | env `MODEL_REGISTRY_PUBLISHING_KEY` compared in constant time | `env-bootstrap` |
| Admin key | env `EIGENINFERENCE_ADMIN_KEY` | `admin` |

Publishing keys are stored as SHA-256 hex (`publishingSHA256Hex`) in
`publishing_api_keys` (`id`, `name`, `key_hash`, `active`, `created_at`,
`last_used_at`); a successful use stamps `last_used_at`
(`MarkPublishingAPIKeyUsed`). Missing or unknown key → `401`.

## Public catalog endpoints

Unauthenticated; used by providers and `scripts/install.sh`.

| Endpoint | Handler | Response |
|---|---|---|
| `GET /v1/models/catalog[?type=text][&include_aliases=1]` | `HandleModelCatalog` ([coordinator/api/catalog/catalog.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/catalog/catalog.go)) | `{"models":[<catalog model>...]}`; with `include_aliases`, also `"aliases"`; cached `time.Minute`; `type` other than `text` → 400 |
| `GET /v1/models/catalog/{id}` | `HandleModelCatalogItem` | one catalog model, or 404 |
| `GET /v1/models/catalog/manifest/{id}` | `HandleModelCatalogManifest` | the stored `ModelManifest` for the active version, or 404 |

Catalog model fields (`catalogModelFromRegistryRecord`): `id`, `s3_name`
(= `r2_prefix`), `display_name`, `model_type` (`text`), `size_gb`
(`total_size_bytes / 1e9`), `architecture`, `description`, `min_ram_gb`,
`active` (status `active`/`beta` **and** version `ready`), `weight_hash`
(= `aggregate_sha256`), `family`, `quantization`, `max_context_length`,
`max_output_length`, `capabilities`, `required_provider_capabilities`,
`runtime_parameters`, `metadata`, `status`, `created`, `version`, `r2_prefix`,
`aggregate_sha256`, `total_size_bytes`, `file_count`, optional
`hugging_face_artifact`, plus the
OpenRouter-shaped `name`, `hugging_face_id`, `input_modalities`,
`output_modalities`, `supported_features`, `supported_sampling_parameters`.

Alias entries with `include_aliases=1` (`catalogAliasesForResponse`): `id`,
`display_name`, `desired_build`, `previous_build` (if set), `retired_builds`,
`primary_build` (the desired build if it is in the catalog, else the previous
build; aliases with neither are omitted).

## Publish tooling

| Tool | Interface | Notes |
|---|---|---|
| `darkbloom-publish hash <dir> --id <model_id> --version <version> [-o manifest.json]` | `provider-swift/Sources/darkbloom-publish/HashCommand.swift` | validates id/version before hashing; writes to stdout without `-o` |
| `scripts/publish-model.sh` | interactive; env `R2_ACCOUNT_ID` (required), `R2_BUCKET` (`darkbloom-models`), `R2_ACCESS_KEY_SECRET` / `R2_SECRET_KEY_SECRET` (GCP Secret Manager names `darkbloom-r2-access-key-id`, `darkbloom-r2-secret-access-key`) | runs the hasher via `swift run -c release`, uploads files with concurrency 8, uploads `manifest.json` last; optional env `HUGGING_FACE_ARTIFACT_JSON` validates an existing public HF artifact and passes it into the printed registration command; prints a `gh workflow run register-model.yml` command; defaults `required_provider_capabilities` to `apple_m5,mlx_nax` for `EigenLabs/Qwen3.8-27B-4bit` |
| `.github/workflows/register-model.yml`, default `publish_revision_only=false` | `model_id`, `version`, `display_name`, `quantization`, positive integer context/output limits, RAM and prices; other inputs mirror the registration request (`capabilities_csv` and `required_provider_capabilities` are comma-separated; `runtime_parameters_json`, `metadata_json` are JSON objects; `hugging_face_artifact_json` is an artifact object or `null`) | validates registration-only inputs, builds the payload with `jq`, and POSTs to `/v1/admin/models/register` |
| Same workflow, `publish_revision_only=true` | `model_id`, `version`, explicit `promote=true`, optional `hugging_face_artifact_json`; registration-only inputs are ignored | POSTs `{"version":"...","hugging_face_artifact":null}` (or the supplied artifact object) to `/v1/admin/models/{encoded_model_id}/publish-revision`; preserves metadata/prices and promotes the revision |

In both workflow modes `coordinator_url` is a choice of `https://api.darkbloom.dev`
(the default) and `https://api.dev.darkbloom.dev`; the job's first step,
`Check coordinator URL`, stops any other value before a step reads the key. Both
use `Authorization: Bearer ${{ secrets.MODEL_REGISTRY_PUBLISHING_KEY }}`. Neither
uploads bytes or uses R2 credentials. The canonical manifest and all serving
files must already be published. Only `model_id` and `version` are required by
the dispatch form; the normal registration step rejects missing registration
fields and nonpositive or noninteger limits, RAM and prices before any HTTP
request. See the [operation decision table](../operations/model-revisions.md#choose-the-operation-first)
for upload versus registry-only work.

Revision-only mode rejects `promote=false` before HTTP because the existing
`publish-revision` action always promotes. It cannot stage an inactive version;
use normal registration with `promote=false` for that operation. The optional
HF source follows the [existing revision retry contract](#admin-actions): null
means R2-only for a new version and preserves the stored source on retry.

## Flint local package exception

| Contract | Value | Source |
|---|---|---|
| Native architecture identity | Exact `flint` | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SupportedModels.swift`, `isSupported(modelType:)` |
| Shard-only local discovery | `model-*.safetensors` plus nonempty regular config of at most 1,048,576 bytes; no synthetic index | `provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift`, `isMLXModel`, `boundedModelConfiguration` |
| Weight format | Official group-64 affine INT4 projections/experts, INT8 embeddings and BF16 sensitive tensors, or documented BF16; strict complete inventory; not NVFP4 | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/Flint/FlintCheckpoint.swift`, `FlintModel.installFlintWeights` |
| KV precision | Native live KV and native checkpoint storage; official export uses BF16 KV | `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2KVQuantizationPolicy.swift`, `resolve` |
| Catalog publication | Separate manifest/review operation; local discovery does not publish to HF/R2 or activate a catalog | `provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift`, `ModelScanner` |

## Muse Glimmer 30B local package

| Contract | Value | Source |
|---|---|---|
| Identity | Exact ids `muse-glimmer-30b` (catalog placeholder), `nvidia/Muse-Glimmer-30B-NVFP4` (upstream local cache name), and `EigenLabs/Muse-Glimmer-30B-NVFP4` (Eigen Labs HF-first / local cache name) with `model_type` `muse_glimmer`; the type under any other id is unsupported. Catalog entries with `metadata.local_only == true` are fetched via `?include_local_only=1`, downloadable in one step (including any catalog-declared `metadata.spec_dec` drafter) via `darkbloom models download` / Desktop Download, and served locally (`--local` / Studio `Local only`) while excluded from coordinator advertisement, network pickers, and Autopilot | `provider-swift/Sources/ProviderCoreFoundation/MuseGlimmerModelPolicy.swift`, `provider-swift/Sources/ProviderCore/Models/ModelCatalog.swift` (`isLocalOnly`), `provider-swift/Sources/ProviderCore/Models/ModelRuntimeRequirements.swift` (`isLocalOnly`, `isLocalEligible`, `isNetworkEligible`), `provider-swift/Sources/ProviderCore/Inference/Engine/EngineV2SupportedModels.swift` (`isSupported(model:)`) |
| Artifact | NVIDIA's NVFP4 snapshot at revision `47818374517751c48c55cde2621594926b1888b6`; the index and every shard verified by SHA-256 before load | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/MuseGlimmer/MuseGlimmerCheckpointPin.swift`, `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MuseGlimmerServingLoad.swift` |
| Scan label | `quantization` `nvfp4`: the repository name carries no bit width the name detector reads | `provider-swift/Sources/ProviderCore/Models/ModelScanner+Discovery.swift` |
| Media | Images, always on (no switch): `is_vision` is advertised whenever the artifact passes its integrity checks (the exact identity, the pinned vision stack in `config.json`, and `config.json`, `processor_config.json` and the index matching their pins, each a bounded regular file), and the load then serves images through the SDK encoder over the verified vision tensors; an encoder that fails to load fails the load. An artifact that fails a check serves text, and its images get a typed 400 (`unsupported_media`; the reason is logged, not sent). Per-request images are hard-capped at `MuseGlimmerVisionPolicy.maximumImagesPerRequest` (16). Video (`video_url`) is explicitly descoped for v1 (text and image only; deferred to a follow-up provider PR, coordinated with `darkbloom-platform#2476` so video is not advertised until wired); the generic media factory is never selected for the type | `provider-swift/Sources/ProviderCoreFoundation/MuseGlimmerVisionPolicy.swift`, `provider-swift/Sources/ProviderCore/Inference/Vision/MuseGlimmerVisionArtifact.swift`, `provider-swift/Sources/ProviderCoreFoundation/ModelMediaPolicy.swift` (`advertisesMedia`) |
| Template | The served template is the publisher's with two edits, the request's date and one parenthesized call argument that the coordinator's renderer (minijinja) needs; the scan's render check and the runtime tokenizer bind the same Python-compatible `tojson` for the type | `provider-swift/Sources/ProviderCoreFoundation/ReferenceTemplateFilters.swift`, `MuseGlimmerTemplateFilters.swift`, `PythonJSONTemplateFilter.swift`, `TemplateRenderCheck.swift` |
| Numerics | One served profile, `MuseGlimmerModelPolicy.servedNumericsProfile`: the SDK's exact windows are turned on for every load (decode and verify rows exact at any row count, prompt chunks on MLX's arithmetic, cut on the model's fixed 1,024-token grid), the tower must then report that profile or the load fails, and the complete-checkpoint fingerprint carries the tower's own report. An SDK pin that renames the profile changes that one constant | `provider-swift/Sources/ProviderCoreFoundation/MuseGlimmerModelPolicy.swift`, `provider-swift/Sources/ProviderCore/Inference/Engine/Factory/MuseGlimmerServingLoad.swift` (`enableExactWindows`) |
| Drafter | The quantized DFlash drafter (`config.json` and `model.safetensors`, 1,968,222,936 bytes) through the verified assistant funnel with the usual artifact limits; the loader also requires the SDK pin `MuseGlimmerDFlashArtifactPin.museGlimmer30BQuantized` (weights `38f92e9a…6a87`, config `af24b73c…e2fd`), so other bytes fail closed. Wide rounds are on by default (`DARKBLOOM_MTP_MUSE_GLIMMER_ROWS` unset or `wide`, up to four rows at `[7, 3, 2, 2]`, `wideRoundDraftTokens`, at most 12 verify rows); `ROWS=2` overrides to paired rounds (`pairedRoundDraftTokens` 3 each, 8 verify rows) and `ROWS=1` to one decoding request drafting `MuseGlimmerModelPolicy.maximumDraftTokens` (7; [configuration](configuration.md)). Not published in the catalog by this change | `libs/mlx-swift-lm/Libraries/MLXLLM/Models/MuseGlimmer/DFlash/MuseGlimmerDFlashLoading.swift`, `provider-swift/Sources/ProviderCore/Inference/MTP/EngineV2MTPAssistant.swift` (`MuseGlimmerDrafterBinding`), `provider-swift/Sources/ProviderCoreFoundation/MuseGlimmerModelPolicy.swift` (`pairedRoundDraftTokens`) |
| Catalog publication | Not part of the provider change; local discovery does not publish or activate a catalog entry | `provider-swift/Sources/ProviderCoreFoundation/ModelScanner.swift`, `ModelScanner` |

## Related

- [`../architecture/model-registry.md`](../architecture/model-registry.md) — why the registry is shaped this way and how routing consumes it.
- [`../operations/model-migration.md`](../operations/model-migration.md) — publishing and alias cutover runbook.
- [api-contracts.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reference/api-contracts.md) — consumer-facing `GET /v1/models`.
- [`protocol-messages.md`](protocol-messages.md) — `desired_models`, `models_update`, `prefetch_model_status` field tables.
- [`configuration.md`](configuration.md) — `MODEL_REGISTRY_CDN_BASE_URL`, `MODEL_REGISTRY_PUBLISHING_KEY`, `DARKBLOOM_R2_CDN_URL`.
