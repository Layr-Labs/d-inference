# SSD KV cache reference

> Last updated: 2026-12-28

Set `DARKBLOOM_USAGE_SQLITE=0` and restart the provider to resume JSON snapshot writes.
Existing SQLite history remains readable. Restoring the default imports JSON on the next write.

Exact on-disk format, paths, identity binding, environment knobs, size and
eviction rules, and per-family reuse capability of the provider's encrypted SSD
prefix-cache tier (`provider-swift/Sources/ProviderCore/KVCacheSSD/`). For how
attention snapshots and complete recurrent checkpoints differ, and which slots
can use them by default, read
[`../architecture/prefix-cache.md`](../architecture/prefix-cache.md).

Shared RAM reuse requires `DARKBLOOM_PREFIX_CACHE_MEMORY=1`. Native-precision
paged attention (eligible Gemma, GPT-OSS, Bonsai and Flint layouts) can index
recyclable pages without a second KV allocation. Packed pages cannot. Recurrent
Qwen3.5/3.6, Qwen4 Exp and Inkling capabilities alone do not host a paged
bank: the generic configuration does not permit paged storage. Normal paged
A3B has no hybrid bank. GLM is excluded; MiMo has its own path. A compatible
contiguous recurrent slot can reserve `min(1 GiB, slot grant / 8)` for a bank.
Diffusion snapshots are separate. Super's opt-in bank replaces durable SSD.
See `EngineV2Factory.prepareProductionBackend` and `PrefixCachePolicy.hybridConfig`.

`MemoryOnlyPrefixCachePolicy` uses the resolved index/bank, not the opt-in,
to exclude shared slots from dedicated `memory_only` reuse. These requests
never use the shared tier or SSD. The isolated pool is demand charged, capped
at `min(8 GiB, fleet headroom / 4)` and off below 1 GiB. `=0` on the memory
switch retains eligible isolated and SSD service; `DARKBLOOM_PREFIX_CACHE=0`
disables all. Refresh the service environment and reload slots after changes.
`EngineV2Bridge+SSDPrefixCache.swift` publishes local SSD telemetry
immediately on write/eviction completions and refreshes every 15 s as a
periodic fallback (`DARKBLOOM_PREFIX_CACHE_STATS_INTERVAL_SECS`, `0` disables).
`EngineV2Bridge+Submission.swift` emits `prefix_cache_lookup_v2` at prefill
completion (Token 1, via `EngineV2RequestUsageSignal.recordPrefillCompletion`)
so `PrefixCacheEvidenceSequencer` unlocks `prefix_cache_ready_v2` receipts
immediately instead of waiting for end-of-decode.

## Paths

The tier owns one root per user, one directory per model.

| Item | Value | Code |
|---|---|---|
| Root | By default `~/Library/Caches/<encryptedCacheNamespace>/kv3/`; a saved `cache.directory` selects `<directory>/<encryptedCacheNamespace>/kv3/`. The namespace is `darkbloom` for production; a dev build has its own ([Dev build identity](../operations/provider-release.md#dev-build-identity)), so the two never share blocks or epochs | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCacheFactory.swift` (`cacheRootDirectory`) |
| Per-model directory | `<root>/<modelKey>/`, `modelKey = SHA256(modelId)` first 12 hex characters | `SSDPrefixCacheFactory.swift` (`cacheDirectory`) |
| Block file | `<tag>.dbk3`, one file per attention block or complete recurrent checkpoint ([block size](../architecture/prefix-cache.md#block-hashing)); `fileExtension = "dbk3"` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDBlockStore.swift` |
| Epoch record | `<modelKey>/cache-epoch.json`, schema `darkbloom.cache-epoch.v1` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDCacheEpochStore.swift` |
| Test root | `DARKBLOOM_PREFIX_CACHE_TEST_ROOT`, honoured only with `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL` affirmative | `SSDPrefixCacheFactory.swift` (`isolatedTestRoot`) |
| Retired root | `darkbloom/kv/` (the pre-v0.7.5 tier) is never read or written; `kv3/` is a sibling, not a subtree | `SSDPrefixCacheFactory.swift` (`ssdRootDirectoryName`) |

The selected volume must pass `CacheVolume.inspect`: local writable APFS with
ownership enabled, an operator-owned directory without group/other write access,
and APFS encryption on external volumes. Missing storage or a UUID mismatch
refuses cache I/O; it never redirects to the default disk. Descriptor walks check
the pinned UUID before creating directories and opening active cache files
(`CacheStorage.validateOpenedDirectory`, `SSDNoFollowIO`).

The `.write-budget` ledger remains at the built-in root for production even when
payloads use another disk. Existing internal usage survives disk selection and
restart; an external volume cannot reset it. Explicit isolated test roots keep
their own ledgers (`CacheStorage.writeBudgetRoot`).

## What one request can leave on disk

A request whose sealed `cache_policy` is `memory_only`
([protocol](protocol-messages.md#sealed-cache-policy)) leaves nothing below.
On a slot with a RAM-only tier it keeps its prefix cache, in wired RAM only
([RAM-only tier](../architecture/prefix-cache.md#ram-only-tier-for-memory_only-requests)):
its receipts are in a range every SSD store refuses or hands to that tier
(`MemoryOnlyReceipt`,
`provider-swift/Sources/ProviderCore/Inference/PrefixCache/RequestCachePolicy.swift`).
Elsewhere it runs with its prefix cache off, so it makes no SSD read, write or
index call (`PrefixCacheSubmissionPolicy`).
No file below holds a token ID or text. Another request may cause these:

| File | Written when | Holds |
|---|---|---|
| `kv3/<model>/<fanout>/<tag>.dbk3`, attention block | The request donates its prefix | One block's KV rows, encrypted; the public header holds the keyed lookup tag, weight hash, layout epoch, shapes and `createdAt` |
| `kv3/<complete model>/<fanout>/<tag>.dbk3`, complete checkpoint | The request donates a checkpoint | Encrypted manifest (a keyed digest of the prefix, tenant scope, position, tensor layout, codec) and tensors (KV, recurrent state, MTP hidden rows, the MTP token tensor as zeros); see [below](#no-token-ids-in-complete-checkpoints) |
| `<tag>.dbk3.darkbloom-tmp.<UUID>` | During either write | Partial ciphertext; removed on failure; a crash orphan becomes eligible for removal after `crashTempTTLSeconds` |
| `kv3/<model>/cache-epoch.json` | A model's first load; each SSD-tier `prefix_cache_lookup_v2` or `prefix_cache_ready_v2` the request sends | Epoch, binding (model ID, hashes, layout epoch, key fingerprint), the next evidence sequence number |
| `kv3/.write-budget`, `kv3/.write-budget-default` | Each charged write, under an owner's limit or the default for the disk | 25 hourly byte counts and a checksum |
| An existing file's mtime | A hit, under the sliding TTL | — |
| `cluster-prefix-v1/v1-<plan>/rank<r>/<tag>.dbpx`, on a pair | The request's prefix on that rank | Encrypted attention rows, recurrent state, MTP hidden rows (history tokens as zeros); the sealed header holds the scope, frontier counts and unkeyed SHA-256 record keys of scope and prompt. Reuse stops at expiry. A cleanup pass can remove a due, unpinned file on the accessible selected volume; expiry is not a deadline for physical deletion. See [cluster records](#cluster-prompt-prefix-records) |
| `cluster-prefix-v1/…/rank<r>/key-check`, `write-window`, `staging/<epoch>/…` | A rank's first record; each record; during a write | A keyed tag of a constant; the window's start and byte count; a partial record |
| `cluster-prefix-v1/…/rank<r>/expiry-ttl` (temp `.expiry-<UUID>.tmp` until renamed) | Rank load, independent of requests | The applied TTL as decimal seconds and a newline; no identity or request data |

Outside the cache, any request, `memory_only` included, still causes these.
None holds prompt or output text, media, token IDs or a prompt digest:

| File | Written when | Holds |
|---|---|---|
| `~/.darkbloom/usage-history.sqlite3`, its `-wal` and `-shm` files, and `usage-history.key` (owner-only, 32 random bytes) | `ProviderUsageHistory` queues each completed coordinator request. `UsageJournal` commits queued records together and retains the latest 4,096 rows. | The request ID's HMAC-SHA256 under that key (not the ID itself; the desktop joins settlements by the same digest), session start, completion time, model, input, output, cached and reasoning token counts |
| `~/.darkbloom/daemon-state.json` | While requests run (`DaemonStateFile`) | Each running request's model, the first 8 hex digits of its request ID's HMAC-SHA256 under a random key the process keeps in memory only (`RunningRequestProgressTracker.ref`), elapsed time, output tokens and speed; served and cached token counters; the last request's time |
| `~/.darkbloom/provider.log` (owner-only, `ProviderLogFile`) | The background service's output (`LaunchAgent`) | Debug builds: request IDs, prompt token counts and timings. Release builds: a fixed line (logger label and call site) for every line outside a short list of request-independent loggers, with no metadata (`ProviderLogRedaction`, `WithheldLogLineHandler`) |
| Unified log | During the request (`ProviderLogger`) | Public lines of a fixed vocabulary with model IDs, counts and timings, and a loop-guard stop's public line with the model, period and span (a debug build adds the request ID and token count; `EngineV2Bridge.loopGuardLine`); a release build logs every free-form line, and every MLX library line, as only the logger's category and call site (`ProviderLogger.unifiedLogRecord`, `ProviderLogRedaction.installMLXLogHandler`); a debug build logs a free-form line private, so macOS stores it redacted, and keeps MLX's lines as MLX logs them |
| `~/.darkbloom/cluster/pair-telemetry.json`, `served-speed.json`, on a pair's leader | Each finished pair request (`ClusterPairTelemetry`) | The engine's generation ID, model, mode, prompt, cached and completion token counts, first-token time, speed, outcome, route and ranks |
| `worker.log` in a pair's setup folder, on each Mac (owner-only, 4 MiB, then rotated) | Each pair request (`ClusterWorkerDiagnosticsLog`) | Worker request IDs and prompt, reused and stored token counts |
| `~/.darkbloom/desktop/usage-history.json` | While the desktop app is open (`DesktopUsageArchive`) | The coordinator's settled records for this Mac: request and job IDs, completion time, token counts, earnings |

On the first write after upgrade, `UsageJournal.migrate` imports the local
`~/.darkbloom/usage-history.json` records using the existing key. It removes
the JSON only after commit, and removes a JSON file it can never read (empty,
truncated, not this user's regular file, or over 4 MB) instead of failing every
write. Into a journal that already holds rows, records older than its oldest go
before it, so an evicted record does not return. Older providers and readers
only understand JSON, so they cannot display the SQLite history after a
downgrade. While an older provider still writes the JSON beside the journal,
`ProviderUsageHistory.read` adds the JSON's records not yet imported. The
desktop settlement archive under `desktop/` is separate.

The provider restores an owner-only mode on the journal's files at its next
record. It moves a journal that is corrupt, linked or not this user's file
aside as `usage-history.sqlite3.unusable-<UUID>` (with its sidecars), starts a
new one, and reopens a journal deleted or replaced while it runs. A new
database first removes `-wal`, `-shm` and `-journal` files older than itself,
so it never replays another database's WAL. A batch whose commit fails stays
queued ahead of later records and is retried with backoff up to 60 seconds.

MLX and Metal caches (the metallib, compiled kernels and pipelines) belong to
the model and binary and hold no request data; nor does the state a request's
model load leaves (the loaded-model list, weight hashes, the speculative
drafter) or a memory-pressure crash marker. macOS can write the pageable memory
of a request in flight to its encrypted swap file and, on a Mac that
hibernates, to its sleep image; the RAM-only tier's entries are wired, so never
swapped, and released before the Mac sleeps. Model-weight files are described
in their own references.

## GPU KV buffer retirement

`SovereignGPUKVScrubber` fills submitted Metal KV buffers with zero on a
dedicated blit queue. Submit a buffer once its producing GPU work has finished.
A consumer on another queue calls `SovereignGPUKVScrubTicket.encodeWait`
before using the buffer. CPU access waits for `wait()` to return successfully.
The add-on hold waits for pending scrubs after releasing reclaimable memory
and keeps the handoff unsettled if a submitted scrub fails. Coverage applies
to buffers explicitly submitted by their owners. SSD checkpoint encryption and
retention have their own rules below.
`provider-swift/Sources/ProviderCore/Security/Sovereign/SovereignGPUKVScrubber.swift`.

## DBK3 file format

Every `.dbk3` file is the reviewed v1 `DBKV` chunked AES-GCM scheme (the
retired `EncryptedKVStore`) with `formatVersion = 3` (`SSDBlockStore.swift`,
header comment and `enum SSDBlockStore`).

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | `magic` = `"DBKV"` (`0x44 0x42 0x4B 0x56`) |
| 4 | 2 | uint16 LE `format_version` = 3 |
| 6 | 2 | uint16 LE flags (reserved, 0) |
| 8 | 12 | `file_IV` (random per file; folded into HKDF info) |
| 20 | 4 | uint32 LE wrapped-DEK length N |
| 24 | N | wrapped DEK = AES-256-GCM(KEK, DEK, AAD = metadata) |
| 24+N | 4 | uint32 LE metadata length M |
| 28+N | M | canonical (sorted-keys) JSON metadata; AAD on every chunk seal |
| 28+N+M | 4 | uint32 LE chunk count |
| … | per chunk | uint32 LE ciphertext length ‖ AES-256-GCM ciphertext ‖ tag |

| Cryptographic detail | Value | Code |
|---|---|---|
| Per-chunk nonce | HKDF-Expand(DEK, info = `"dbkv-chunk-v3"` ‖ `file_IV` ‖ uint32 BE chunk index, L = 12) | `SSDBlockStore.swift` (`chunkInfoPrefix`) |
| KEK | Secure-Enclave-rooted and Keychain-persisted (service `io.darkbloom.kv.kek.v2`; a dev build uses `io.darkbloom.dev.kv.kek.v2`) in the key epoch's access group, `SLDQ2GJ6TL.io.darkbloom.provider.keys.e<epoch>` (`KeychainAccessGroup.ownKeys()`), which a build of an earlier epoch cannot open (threat T-073). The entries earlier epochs left (`KeychainWrappedKEKStorage.retiredEntries`: `…kv.kek.v1` and `…kv.kek.v2` in the shared group `SLDQ2GJ6TL.io.darkbloom.provider`, and from epoch 3 on in the previous epoch's) are never read and are deleted at every load of the current key, before it is opened or created; a failed deletion is logged (except in a build without the Keychain access group) and retried at the next load (`KeychainWrappedKEKStorage.retireEarlierGenerations`, from `SSDCacheKeyMaterial.load`, also for the DEBUG key file). Caches written under an earlier KEK no longer authenticate and are rebuilt once after the update. An entry that fails authentication under the current Secure Enclave identity, or holds no 32-byte key, is replaced by a fresh KEK; a backend failure such as a locked keychain is reported and leaves it. `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL` permits fallback to an in-memory KEK whose ciphertext cannot be reused after process exit. A DEBUG build with `DARKBLOOM_DEBUG_CACHE_KEY_FILE` derives a persistent KEK from that operator-created file instead; release builds do not contain this path. A process serving the Darkbloom network (`darkbloom start --foreground` for Darkbloom or Both) opens, creates and retires no persistent KEK: every store uses one random KEK created in that process's memory and never written, so its caches are not reused after a restart; Only me keeps the persistent KEK | `SSDCacheKeyMaterial.swift` (`load`, `SSDCacheKeyScope`), `provider-swift/Sources/ProviderCore/KVCache/KVCacheKEK.swift` (`replaceUnusable`), `SSDPrefixCacheFactory.swift` (`ephemeralAllowed`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDDebugCacheKeyFile.swift` |
| Lookup key | `K_lookup = HKDF-SHA256-Expand(PRK: KEK, info: "dbkv3-lookup-v1", L = 32)` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDLookupKeys.swift` |
| File-name tag | `HMAC-SHA256(K_lookup, "dbkv3-name-v1" ‖ u64le(len(salt)) ‖ salt ‖ chainHash)`, truncated to `truncatedTagLength = 16` bytes; full tag authenticated in metadata | `SSDLookupKeys.swift` |
| Window sidecar tags | `"dbkv3-window-v1"`, `"dbkv3-window-base-v1"` domains (format only; `DARKBLOOM_PREFIX_CACHE_SSD_WINDOW_SIDECAR` off; no restore consumer) | `SSDLookupKeys.swift`, `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDWindowSidecar.swift` |
| Streaming read | `SSDBlockChunkCursor` returns one authenticated chunk per call in file order, or skips one unread, then checks EOF and file identity; `readStreaming` drives one cursor. Complete-checkpoint restores open the chain once with `tracksIdentity: true` and reuse the already-open cursors positioned at chunk 1 whenever `persistRecency` does not update the leaf file's mtime (`SSDHybridCheckpointStore+ReadAttempt.swift`). When a resident L1 bank is hosted alongside complete SSD L2, `EngineV2Bridge` advertises `.memory` evidence and skips SSD staging when L1 covers at least as many tokens; sub-millisecond SSD checkpoint receipts floor `stageMs` to `>= 1.0` (`PrefixCacheEvidenceSequencer`). A field or chunk that one read returns whole is kept as read rather than copied into a second buffer (`SSDBlockStore.readExactly`). Each read runs in its own autorelease pool (`FileHandle.readDrained`), so a streamed restore holds the chunks in use, not every chunk it read | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDBlockChunkCursor.swift`, `SSDBlockStore.swift` (`readExactly`), `SSDHybridCheckpointStore+ReadAttempt.swift`, `PrefixCacheEvidenceSequencer.swift` |
| Temp files | `tempMarker = "darkbloom-tmp"`, crash-orphan TTL `crashTempTTLSeconds = 3600` | `SSDBlockStore.swift` |
| Path safety | Descriptor-relative no-follow traversal; nonblocking final read/touch opens followed by regular-file validation | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDNoFollowIO.swift`, `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDBlockPathGuard.swift` |

Read and touch open the final entry with `O_NONBLOCK` before descriptor-based
regular-file validation. Replacing a cache entry with a FIFO cannot make
these opens wait for a writer. Invalid targets are rejected; normal file
reads and timestamp updates retain their existing behavior. Epoch metadata
reads use the same helper. This is local filesystem availability hardening,
not a change to authentication, encryption, retention or cache identity
(`SSDNoFollowIO.swift`, `openRegularFileForReading`, `touchRegularFile`;
`SSDCacheEpochStore.swift`, `readRecord`).

`SSDPrefixCacheFactory` binds a digest of the build (program, Metal library and
macOS version) and the inference settings to the attention block layout epoch
(`PrefixCachePolicy.attentionCheckpointEpoch`). An update, or changing or
removing a kernel override, invalidates old blocks on restart. Complete checkpoints bind the same settings through their
numerics fingerprint (`PrefixCachePolicy+CheckpointIdentity.swift`).

A disk observer sees the lookup tag, the weight hash, the layout epoch, block
shape descriptors and `createdAt`; never raw chain hashes, token ids or counts,
scope values, or request ids (`SSDBlockStore.swift` header). A delta checkpoint
adds `parentCommitment`, which only a holder of `K_lookup` can pair with its
parent file ([delta checkpoints](#delta-complete-checkpoints)).

A confirmed missing parent directory is file absence, not corruption. The
resident-preflight regression creates actual malformed DBK3 files: equal or
shorter SSD matches must avoid reading them, while a longer match must reject
the malformed data. Missing-parent status and typed `ENOENT` reads have separate
coverage (`SSDNoFollowIOSpecialFileTests`, `EngineV2BridgeTests`). A complete
checkpoint that the startup scan finds past its TTL is expiry, not corruption
either: it is removed like any expired file and is not counted in
`corrupt_drops_total` (`SSDHybridCheckpointStore.scanOnDisk`).

During clean model unloads (`ProviderLoop+ModelLoading.swift`,
`ProviderLoop+NemotronSuper.swift`, `ProviderLoop+NativeMiMo.swift`),
`publishLoadedPrefixCacheSnapshot()` filters out `modelsUnloading` before
`bridge.shutdown()` closes the slot's SSD cache store so concurrent heartbeats
never emit false `.error / .cacheInitFailed / .cacheClosed` statuses. On
attention-only reload, `SSDPrefixCache.scanOnDisk()` notifies registered
scan-ready observers (`addOnScanReadyObserver`, `EngineV2Runtime.prefixCacheReadyUpdates`)
when `scanReady` flips `false -> true`, immediately refreshing bridge telemetry
and firing an event heartbeat instead of waiting up to 5 s for the next baseline
heartbeat.

Ordinary and hybrid startup scans, including the hybrid store's pinned-descriptor
recovery scan (`SSDRecoveryPinnedScanner`), require exactly 60 wrapped-key bytes
and limit metadata to 1 MiB per file. Each charges header reads against a
cumulative 16 MiB budget (`SSDBlockStore.defaultMaximumScanHeaderBytes`) before
reading. Exhausting the budget discards the partial index and leaves SSD reuse
unavailable for that scan.

## Bounded attention-block staging

Attention snapshots retain their existing DBK3 block format. Staging validates
and reserves one final native destination per tensor, then copies each
authenticated chunk directly into its head/token position. It does not collect
the entire decrypted run or concatenate per-block arrays. The window-sidecar
reader uses the same bounded builder; sidecar restoration still has no engine
consumer (`SSDNativePrefixBuilder.swift`, `SSDPrefixCache.swift`, `stage`).

| Contract | Bound / behavior | Code |
|---|---|---|
| Encrypted chunk / metadata | `maximumChunkBytes = 16 * 1_024 * 1_024`; `maximumMetadataBytes = 1_024 * 1_024`; invalid geometry or sizes fail before tensor allocation | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDNativePrefixBuilder.swift` |
| Initial shared reservation | Encoded run bytes plus `4 * min(runBytes, maximumChunkBytes) + 4 * min(runBytes, maximumMetadataBytes)`; scratch is at most 68 MiB regardless of prefix length | `SSDNativePrefixBuilder.swift` (`stagingPeakBytes`) |
| Corrupt suffix | Only fully authenticated blocks commit. A still-useful shorter run reserves original destination bytes plus its largest compact tensor, then replaces one tensor at a time before reducing the charge | `SSDNativePrefixBuilder.swift` (`compactionPeakBytes`, `finish`), `SSDPrefixCache.swift` (`stage`) |
| Refusal / cancellation | Drop private destinations before returning the reservation; successful staging retains exactly the resulting native bytes | `SSDPrefixCache.swift` (`stage`) |

## Complete checkpoint payload

Complete recurrent and historical attention checkpoints use separate
domain-separated model roots within the same `kv3/`
hierarchy and box-wide maintainer. Its DBK3 header describes opaque byte
segments; encrypted chunk 0 contains the manifest: a keyed digest of the
prefix, tenant scope, checkpoint position, tensor roles/shapes/dtypes and MTP
codec. No public header field exposes those token boundaries
(`SSDHybridCheckpointStoreFactory.swift`, `SSDHybridCheckpointEnvelope.swift`).

### No token IDs in complete checkpoints

| Contract | Behavior | Code |
|---|---|---|
| Prefix | Chunk 0 stores `prefixDigest` = `HMAC-SHA256(K_lookup, "dbkv3-checkpoint-prefix-v1" ‖ u64le(count) ‖ each token as u32le)` in place of the manifest's `prefixTokens` (or the diffusion layout's `packedPrefixTokens`). A restore recomputes it from the request's own prompt and rebuilds the manifest with that prompt's tokens; another prompt is refused as an incompatible file | `SSDLookupKeys.swift` (`checkpointPrefixDigest`), `SSDHybridCheckpointEnvelope.swift` (`storedManifestBytes`, `decodeManifest`) |
| MTP token tensor | An `assistantTokens` tensor of `n` int32 elements is the prefix's last `n` tokens (Qwen and Nemotron `n = position - 1`, MiMo `n = position`, Super its queued rows): every assistant's codec checks exactly that. The writer checks it and stores zeros (a different tensor is never written), and a restore streams the prompt's tokens in their place | `SSDHybridCheckpointEnvelope.swift` (`storedSegment`, `tokenTensorBytes`), `SSDHybridCheckpointStore+Write.swift`, `SSDHybridCheckpointStore+ChainRead.swift` (`streamChain`) |
| Format | Format 2 folds `darkbloom-complete-checkpoint-envelope-v2` into each file's layout epoch and the model's epoch-record binding; the model directory keeps its format-1 name for the same build (`directoryEpoch`, which also binds the build). Each build keeps its complete-checkpoint files in its own directory and never reads another build's files. After an update or a rollback, the other build's files are not reused. They become eligible for removal once unused (unmodified) for `DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS` (1,800 s by default and at most). While the provider runs on its own (not as a pair member) and its cache volume has been available since it started, maintenance (every 60 s, and once each time a model's cache opens) removes them after that, or earlier if the disk budget needs the space. Otherwise they remain on disk: while the provider isn't running, serves as a pair member or started without its cache volume, until it next runs on its own with that volume available; after the cache location changed, because another location isn't walked, until that location is selected again; and when a file or directory can't be read (a malformed header, an unreadable or foreign cache record, a symbolic link or a misnamed entry), until the cache is cleared or the provider is uninstalled. Empty directories stay. Files written by builds before this change can contain prompt token IDs until removed. Requests with `cache_policy` `memory_only` are unaffected: they never write cache files. A write's leftover temp file becomes eligible at the crash-temp sweep (`SSDWholeRootMaintainer`, `SSDPrefixCacheFactory`). A format-1 chunk 0 that reached a reader anyway is refused as corrupt and deleted | `SSDHybridCheckpointEnvelope.swift` (`layoutEpoch`, `directoryEpoch`), `SSDCacheEpochStore.swift` (`init`), `SSDHybridCheckpointStoreFactory.swift` (`namespace`) |

| Contract | Bound / behavior | Code |
|---|---|---|
| Encrypted manifest | `maximumEncodedBytes = 1 << 20`; validated before allocation | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CompleteCheckpointContract.swift` |
| Tensor segment | `maximumSegmentBytes = 4 << 20`; logical segments stream through authenticated DBK3 chunks | `CompleteCheckpointContract.swift`, `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDBlockStore+Streaming.swift` |
| Initial read admission | Metadata-only candidate match precedes any file read. Shared mode reserves `ioScratchBytes = 20 << 20` (plus the parallel stage's read-ahead, below) once in the provider ledger; its native IO lease does not duplicate that charge. Contiguous compatibility keeps its existing two-ledger path | `SSDHybridCheckpointStore+Read.swift` (`stage`), `EngineV2+CompleteCheckpoint.swift` (`reserveCompleteCheckpointReadScratch`) |
| Import admission | Authenticate manifest → allocation-free import plan → native per-buffer destination, scratch and metadata admission → bounded whole-file read. Shared native ownership is separate from provider host IO | `SSDHybridCheckpointStore+ReadAttempt.swift` (`readCheckpoint`), `CompleteCheckpointImportPlan.swift` (`allocate`) |
| Same-file coordination | A stage read holds its leaf file's per-file lease in shared mode, so concurrent restores of one checkpoint read it together. Writers, duplicate validation, scans and retirement hold the lease exclusively. Requests are granted in arrival order and a queued exclusive request holds back later readers; scans and retirement never wait and skip a file that any request holds or awaits. A reader changes a file only while nothing else holds or awaits it, without waiting: its leaf through an upgrade of its shared lease, an ancestor through a free exclusive lease. It then rewrites an mtime that is at least `ttlSeconds / 30` old (60 s at the default TTL) or in the future, and removes a file that failed authentication. A busy file keeps its mtime; a busy corrupt file stays indexed and fails each later read until a reader finds it alone, a same-tag writer's validation removes it, or it expires | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDCheckpointFileCoordinator.swift`, `SSDHybridCheckpointStore+ReadAttempt.swift` (`persistRecency`, `whileSoleHolder`) |
| Provider-staged destinations | The provider-staged (non-native-bound) import creates contiguous destinations, paged segment storage and recent rows already available from zeroed host bytes, then skips `eval` and stream fences for them. Staging therefore never waits for MLX-Swift's process-wide `evalLock`, which the engine holds for a whole prefill chunk. The zero source is read by the copy and can briefly commit up to one destination outside the MLX allocator, so the import plan charges the largest as staging scratch. When the restore publishes into a segmented pool, the backing that pool grows for the rest of the request's length uses the pool's own growth mode, as admission growth does (`PagedKVPool.importCheckpoint`): with segment retention and `DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS` on, new segments whose size is a whole number of VM pages wrap zero-fill-on-demand host pages; other sizes keep the device fill. Native-bound imports keep device allocation | `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CheckpointHostZeros.swift` (`MLXArray.cbv2HostZeros`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CompleteCheckpointTransfer.swift` (`CBv2CompleteCheckpointImport`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/PagedCheckpointStorage.swift` (`CBv2PagedCheckpointStorage`, `hostMaterialized`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CompleteCheckpointImportPlan.swift` (`CBv2CompleteCheckpointImportPlan.scratchBytes`, `evaluateUnavailable`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/PagedKVPool+CheckpointImport.swift` (`importCheckpoint`) |
| Lossy-to-native conversion | CPU row encoding/decoding; `64 << 10` bytes of conversion scratch, reserved per export read and in the import plan. An export read also reserves one batch: up to `256 << 10` bytes of a head's consecutive native rows, read from the source at once, and their coded rows (`CBv2NativeCheckpointRowCodec.exportBatchBytes`). It codes the batch on up to `exportCodingWorkers` cores (a quarter of the active ones, one to four), each with its own prepared row encoder (`CBv2PreparedNativeCheckpointRowEncoder`, `CBv2NativeCheckpointBatchCoding`) that reuses its row buffers and one representability decoder; the bytes and the first refusal are the scalar codec's, row by row. Import reuses row buffers, retains at most one fragmented input row, and batches validated native writes up to `16 << 10` bytes within that allowance. Native destination sizes, not encoded bytes, price restored state | `NativeCheckpointRowCodec.swift`, `NativeQuantizedCheckpointTensorSource.swift`, `CompleteCheckpointImportPlan.swift`, `NativeQuantizedCheckpointRestore.swift` |
| Idle state | Metadata index only; no resident tensor bank or persistent slot carve | `SSDHybridCheckpointStore.swift`, `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy.swift` (`isMemoryEnabled`) |
| Imported lifetime | Single-use staged state retains native owners through aliases. Paged adoption replaces temporary staging with the full request promise and actual backing; recurrent/MTP auxiliary state has its own charge | `CompleteCheckpointTransfer.swift` |
| Host IO lifetime | Read/decrypt aliases retire before the read charge returns; writers claim host buffers before encoding and release them after the complete write stack drains | `SSDHybridCheckpointStore+ReadAttempt.swift` (`readCheckpoint`), `SSDHybridCheckpointStore+Write.swift` (`write`) |
| Durable ready | Only supplied actual input checkpoint after committed write and engine donor/export retirement; requires request mode echo | `SSDHybridCheckpointStore+Write.swift`, `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCacheEvidenceSequencer.swift` |
| Terminal generated ready | With `DARKBLOOM_PREFIX_CHECKPOINT_GENERATED` on, a donation's confirmed token vector may extend past the prompt and include one token after a terminal checkpoint at a 256-aligned position. After the write guard (`manifest.position < tokens.count`, manifest prefix) accepts it, `extendReadyReceipt` replaces the ready receipt's hash/tag chain only when the new chain is longer and starts with the registered prompt chain, so the terminal block resolves in `publishReady`. The explicit checkpoint receipt advertises only anchors at or below the lookup prompt anchor and recalculates its saved tokens, leaving a terminal file resolvable provider-locally but not coordinator-verified; with the switch off neither extension nor filtering runs. Terminal anchors wait on the coordinator generated-anchor protocol and on MTP assistant, decode-vs-prefill parity and verbatim-render qualification | `SSDHybridCheckpointStore+Maintenance.swift` (`extendReadyReceipt`, `publishReady`), `SSDHybridCheckpointStore+Write.swift` (`prepareWriteJob`), `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCacheEvidenceSequencer.swift` (`handleReady`), paired SDK #619 `CBv2TerminalGeneratedCheckpoint` |
| Ready stage estimate | `stage_ms` is the largest ready file's bytes at `conservativeStageBytesPerSecond` plus an exponentially weighted average (newest weight 0.25) of how much longer this store's first-attempt restores took than their byte price. The first restore replaces the layout's prior: `glm5NextPriorOverheadMilliseconds = 935` for both GLM5-Next layouts (median of nine M5 Ultra restores of the exact layout), 0 otherwise. The coordinator scores a holder with it until a hit's measured lookup `stage_ms` replaces it ([`Holder.StageCostAt`](https://github.com/Layr-Labs/darkbloom-platform/blob/d7be846198448baded8c933cacce63f20541f7ed/coordinator/internal/registry/cachetracker/holder.go)) | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDCheckpointStageCost.swift`, `SSDHybridCheckpointStore+Maintenance.swift` (`publishReady`), `SSDHybridCheckpointStore+Read.swift` (`stage`) |
| Disk compatibility | Verified model/template, binary, loaded metallib, OS and numerical/MTP settings, plus actual native dtype, effective checkpoint profile and storage geometry | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+CheckpointIdentity.swift`, `CompleteCheckpointStorageIdentity.swift` |
| Numerical environment identity | Process and slot values whose keys start with `MLX_`, `DARKBLOOM_CBV2_`, `DARKBLOOM_QWEN_`, `DARKBLOOM_MTP_`, `DARKBLOOM_GPTOSS_` or `DARKBLOOM_GEMMA4_`; native `mimo_v2` additionally binds its `DARKBLOOM_MIMO_` controls. Changing an included optimization or rollback setting selects a different disk namespace | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy+CheckpointIdentity.swift` (`completeCheckpointIdentity`) |

| Complete layout | Payload | Loaded gate |
|---|---|---|
| `native-contiguous-full-recurrent-v1` | Native full KV, recurrent state and optional typed MTP history | Owning full-attention rows, supported native types and complete recurrent codec |
| `native-paged-full-recurrent-v1` | Same complete recurrent state, imported into independent segmented pages | Same codec plus resolved segmented paging and observed native types |
| `affine-paged-full-recurrent-v1` | Packed mirror of all attention rows plus exact native recent band, native recurrence and optional MTP history | Resolved quantized segmented pool and exact complete codec |
| `affine-paged-historical-attention-v1` | Packed/native owning rows and exact historical windows, with borrower map | Resolved mixed storage and exact historical codec |
| `native-paged-historical-attention-v2` | Owning full rows and exact historical window contents, with absolute positions and borrower map | Loaded historical capability, resolved segmented paging, exact ordered attention map; assistant absent or stateless |
| `native-contiguous-historical-attention-v1` | Exact native owning full/window rows, imported into contiguous native capacity | Loaded historical capability and explicitly observed native types; assistant absent or stateless |
| `native-paged-affine-checkpoint-full-recurrent-v1` | Older attention rows encoded, exact native recent rows and recurrent state; native paged restore | Eligible native segmented pool and recurrent complete codec; no persistent assistant |
| `native-paged-affine-checkpoint-full-recurrent-mtp-v1` | Same payload plus the assistant's exact typed MTP history and its codec ID | Same, beside an assistant declaring `CBv2MTPExactHistoryPrefixCheckpointCoding` (the Nemotron Super assistant) |
| `native-paged-glm5next-affine-checkpoint-full-state-v1` | GLM5-Next full state with only the older latent rows encoded; see below | Eligible GLM latent geometry, unquantized segmented pool, assistant absent or exact-history (`resolveGLM5Next`) |
| `native-paged-affine-checkpoint-historical-attention-v1` | Encoded older owning full/window rows and native recent rows; native paged restore | Eligible loaded historical capability and native segmented pool |
| `native-contiguous-affine-checkpoint-full-recurrent-v1` | Same lossy/native recurrent payload; native contiguous restore | Eligible native contiguous recurrent complete codec; no persistent assistant |
| `native-contiguous-affine-checkpoint-historical-attention-v1` | Same lossy/native historical payload; native contiguous restore | Eligible loaded historical capability and observed native types |

Layout constants and validation live in `CompleteCheckpointContract.swift` and
`HistoricalAttentionLayout.swift`; provider selection is
`EngineV2SlotFactory+CompletePrefixCache.swift` (`completeCheckpointStorage`).
Without an effective checkpoint profile, GLM5-Next uses
`native-paged-glm5next-full-state-v2`: asymmetric
latent/index/gate/validity rows, the KDA convolution history and the exact FP32
KDA recurrent state, plus the MTP prefix tensors at their own native dtypes. The
live pool and state keep these rows in FP32, but the latent keys, the `[index
keys, pool gates, 0/1 validity]` values row and the convolution history only
widen the model's activation dtype. The encrypted manifest's
`glm5NextState.storage` records each of those three roles' wire dtype, and the
export writes them at that dtype: BF16 for `glm-5.3-flash`, whose producing
weights, norms and pool gates are all BF16. Narrowing refuses (the donation
fails, no file is written) if any element is not exactly representable, and
import widens back to the original FP32 bits, so restore stays lossless. The
recurrent state is accumulated in FP32 and is always written in FP32. The
loaded target declares the role dtypes by the same promotion its forward pass
applies (`GLM5NextTextModel.glm5NextPagedPayloadStorage`); a target with FP32
activations keeps every role FP32. The retired all-FP32
`native-paged-glm5next-full-state-v1` spelling is refused, and its different
layout epoch keeps v1 files outside a v2 store's namespace until the TTL sweep
removes them. The shared narrowing/widening helper is
`CBv2CheckpointHalfPrecision`
(`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/GLM5Next/GLM5NextCompleteCheckpointLayout.swift`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CheckpointHalfPrecision.swift`,
`provider-swift/Sources/ProviderCore/KVCacheSSD/SSDHybridCheckpointStoreFactory.swift`).

With an effective checkpoint profile GLM5-Next writes
`native-paged-glm5next-affine-checkpoint-full-state-v1` instead. Only the latent
keys role changes: a `uint8` stream per layer of the older coded rows followed
by the last `min(recentTokenCount, retainedTokens)` rows at the latent wire dtype
(BF16 for `glm-5.3-flash`). Import decodes the coded rows and widens the band
into the FP32 pages. The odd-width values row, the convolution history, the FP32
recurrent state and the MTP prefix tensors keep the v2 payload and restore bit
for bit; older latent rows are approximate
(`CBv2CompleteCheckpointStorageQuantization.resolveGLM5Next`,
`CBv2GLM5NextCompleteCheckpointLayout.latentQuantization`,
`libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Prefix/CheckpointStorageQuantization.swift`).

| `glm-5.3-flash` checkpoint (DBK3 file, M5 Ultra, 2026-10-24) | `native` | `balanced` |
|---|---:|---:|
| 1,024 tokens (the donation anchor) | 168.2 MB | 161.3 MB |
| 1,792 tokens | 182.4 MB | 169.5 MB |
| 8,192 tokens | 300.5 MB | 238.1 MB |
| 32,768 tokens | 754.2 MB | 501.5 MB |

| `glm-5.3-flash` checkpoint (DBK3 file, measured on an M5 Ultra) | Size |
|---|---:|
| 2,048 tokens | 187.1 MB |
| 8,192 tokens | 300.5 MB |
| 30,720 tokens | 716.4 MB |
| Per token | 18.5 KB |
| Fixed part (mostly the FP32 KDA recurrent state) | 149.3 MB |

A donation also writes the 2,048-token anchor, so a 30,720-token donation
writes 904 MB. A full 262,144-token context checkpoint is about 5.0 GB, inside
the 7 GiB large-memory staging cap (optional 16 GiB at 128 GiB
and above).
See the [GLM integration gates](../design/glm53-flash-native.md).

The managed `nvidia-nemotron-3.5-super` slot writes `native-paged-full-recurrent-v1`
by default (`NemotronSuperLocalPrefixCache.checkpointPrecision`), so a restore
continues a cold prefill bit for bit. The global
`engine_v2_kv_checkpoint_quantization` does not apply to Super; Super's own
`engine_v2_kv_checkpoint_quantization_by_model` entry or
`DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION` still selects a profile. A profile such
as `balanced` writes `native-paged-affine-checkpoint-full-recurrent-mtp-v1`
while the slot speculates and `native-paged-affine-checkpoint-full-recurrent-v1`
target-only. It shrinks the 8 attention layers (2 KV heads × 128) from 8 KiB to
2.5 KiB per token past the exact 128-token band; the MTP history (1 KiB per
token) and the fixed part (the FP32 SSM state, convolution state and MTP
frontier, 173.9 MB) stay exact. Native files can be
[delta checkpoints](#delta-complete-checkpoints) on the target-only owner. The
speculating owner's MTP history (`[1, heads, rows, headDim]`) has no delta row
layout, so it writes complete files.

| `nvidia-nemotron-3.5-super` checkpoint (DBK3 file, measured on an M3 Ultra) | `native` | `balanced` |
|---|---:|---:|
| 2,048 tokens | 192.8 MB | 182.0 MB |
| 8,192 tokens | 249.5 MB | 204.0 MB |
| 30,720 tokens | 457.2 MB | 284.9 MB |
| Per token | 9.2 KB | 3.6 KB |

Historical windows capture the last `min(M, W)` tokens at boundary M and restore
with base `max(0, M - W)`. Window copies finish before successor writes. Ordinary
attention snapshots and their optional unused window sidecar remain separate.

The six lossy layouts (the four `native-*-affine-checkpoint-*` layouts, the
`-mtp-v1` recurrent variant and the GLM5-Next variant) set
`checkpointQuantization` and `checkpointNativeDTypes` in the encrypted manifest.
`CBv2CompleteCheckpointManifest.usesLossyNativeCheckpoint` identifies those
layouts; it is a derived property, not another serialized field. Other layouts
reject the new fields rather than reinterpret their payloads. The `-mtp-v1`
variant requires an assistant codec ID and the GLM5-Next variant may carry one;
the other four refuse it.
The codec checks exact profile, native types, layout, identity, tenant salt,
prefix and tensor descriptors before creating an import stage.

For these lossy layouts, an encoded K/V head is a `uint8` stream of older coded
rows followed by the exact last `min(recentTokenCount, retainedTokens)` native
rows, with no packed recent mirror. Native owners and permitted auxiliary
tensors keep typed native payloads. Restore reconstructs private native state;
its older rows are approximate and do not recover their original bits.

The existing live-packed `affine-paged-*` layouts instead retain **all** coded
rows followed by the original native recent band. That band is private input
scratch until the active row's own copy completes; its pre-existing packed
mirror survives aging without another encoder. The separate checkpoint request
does not replace this live-packed format. Resolved profiles and native-owner
exemptions separate compatibility identities. See the
[execution and checkpoint contract](../architecture/kv-cache-quantization.md).

Validation artifacts, source scopes and model-measurement limits are linked from
[the cache architecture](../architecture/prefix-cache.md#streamed-complete-checkpoints).
Earlier resident-cache measurements do not establish SSD latency or restart reuse.

### Checkpoints that wait in memory

Most checkpoints are never read again, and those that are read are mostly read
within minutes. With `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW=1` (off by default), an
admitted checkpoint is encoded and encrypted as before, but its bytes stay in
memory (`SSDHeldFiles`) instead of going to the file. It has the same tag, index
entry, readiness announcement and TTL as a file, and `SSDBlockChunkCursor` reads
it through the same authentication; no disk write or write budget is spent. Each
file's memory is a mapping of its own (`SSDHeldMemory`), so macOS has it back as
soon as the file leaves; `malloc` would keep most of it, and the model load it
was given up for would be refused.

| Event | What happens |
|---|---|
| A new checkpoint needs room | The least recently used ones leave first, unread ones without a sign of reuse 4 minutes earlier (`likelyReuseBonusSeconds`). One that was read, or belongs to a conversation or a prompt this Mac has seen before, within the last 10 minutes (`warmSeconds`) is written to its file; the others are let go. Where it is only running requests that hold the memory for the moment, none is written for that: only files not worth a write leave, and if that isn't enough the new checkpoint itself is written at once |
| A model is unloaded, a load needs the memory or leaves less of it to wait in, or the Mac sleeps | Those that were read, or belong to a conversation, are written first, the newest first, for at most 3 seconds, a switch's unload and load together (`settleLimit`; without a limit when only the budget shrinks); the rest is let go. The limit stops a write within its file, so a slow disk costs saved work and not the time until the new model answers, and the writes go past macOS's file cache (`SSDHeldMemory.writeDirectly`): a file's memory is only given back once the disk has it, never while it waits in the cache of the very memory the load needs. `darkbloom_ssd_held_disk_bytes_total` over `darkbloom_ssd_held_disk_milliseconds_total` is the disk's real rate. A reload in the same process finds the written ones |
| The provider stops | They are let go. Their key ends with the process, so no file could be read after a restart either |
| Other programs need memory | They are let go, unwritten, until a quarter of their budget is free beside the rest (`yieldToOtherPrograms`), while macOS has less available than this process may still use. The look at macOS's current figures comes once a second, and up to twenty times as often when little is free. That is long before the app's other reserves go |
| A request or memory pressure needs the memory | They are let go at once, unwritten, before anything else (`MemoryOnlyCheckpointPool` passes the release on). A later prompt finds an ordinary miss |
| Nobody read it for 20 minutes (`unreadSeconds`; a conversation's waits for its whole TTL), or its TTL passed since the last read | It is let go |
| The file is larger than half of what the files may use now | It is written at once, as with the switch off, within the daily limit and its order |

Only checkpoints whose key ends with the process wait (`SSDHeldFilesPolicy.applies`):
those of a Mac that serves the network. Only me keeps its key, so its caches
outlive a restart; it writes every checkpoint at once, under the limits of the
switch off.

The budget is two thirds of the serving set's KV headroom, at most 24 GiB, or
48 GiB on Macs with 256 GB of memory or more (`defaultCapBytes`). Below
16 GiB (10 with `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_SMALL=1`, off by default), and on
Macs with less than 96 GB of memory, nothing waits and every checkpoint is written
at once; the limit and order are then those with the switch off, except below
96 GB, where the disk's limit applies. Every byte is charged to the
process ledger. A new checkpoint leaves a quarter of the budget free there for
requests: while they use more, older checkpoints leave until it is free again.
`memory_only` requests
never use this path: their checkpoints go to the RAM-only tier before it, and no
checkpoint of theirs is ever written. A crash loses the waiting checkpoints.
`GET /metrics` reports them as `darkbloom_ssd_held_*`, releases by reason.

### Delta complete checkpoints

A request whose stage the engine consumed holds the restored file's rows byte
for byte, so its later checkpoints store only the rows that file lacks.

| Contract | Bound / behavior | Code |
|---|---|---|
| Eligible layout | `native-paged-full-recurrent-v1` and `native-contiguous-full-recurrent-v1`: K/V and Qwen4 QSA text indexer tensors (`indexKeys`, 2-D `[1, position]` `indexPositions`) store rows `[P, D)`. Full v1 assistant history appends `[P-1, D-1)`. The bounded v2 window moves: `assistantHidden` and `assistantTokens` are replaced whole in the leaf, like recurrent, convolution, frontier and `pooledIndexKeys` tensors. Ancestor copies are skipped unread. `native-paged-historical-attention-v2`: owning full-attention K/V layers store rows `[P, D)`; sliding-window K/V layers are stored whole in the leaf. Other layouts (including lossy quantized historical layouts), cold requests, media checkpoints and a negative `DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS` write complete files | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDCheckpointDeltaLayout.swift`, `SSDHybridCheckpointStore+Write.swift` (`deltaEnvelope`) |
| Parent | The restored file, or its chain's root once the chain holds `maximumChainFiles = 8` files; a chain must also fit both `maxReadBytes` and `maxStageMillis` under conservative raw-file byte accounting (`SSDBlockIndex.chain` sums on-disk file sizes across all chain links, including skipped ancestor replaced-tensor chunks, so startup scans stay header-only without decrypting manifests), else the turn rebases onto the root or writes a complete file. A delta is written only on a parent chain within its TTL, checked again before the write. Under a fixed TTL it also needs at least half a TTL of reuse left on every link; otherwise the turn writes a complete checkpoint. A re-donation of an expired or orphaned-parent checkpoint writes it again, and a ready message advertises only a chain within its TTL and stage caps | `SSDHybridCheckpointStore+Write.swift` (`deltaEnvelope`), `SSDHybridCheckpointStore+Maintenance.swift` (`publishReady`) |
| Binding | Public `parentCommitment = HMAC(K_lookup, "dbkv3-checkpoint-parent-v1" ‖ parent full tag ‖ parent file IV)`, in the AAD; the scan pairs it with each file's own tag and IV | `SSDLookupKeys.swift` (`checkpointParentCommitmentHex`), `SSDHybridCheckpointStore+Maintenance.swift` (`scanOnDisk`) |
| Restore | A candidate is the whole chain, every link fresh and its bytes within the stage caps. The reader holds only the leaf: ancestors are read unlocked, their chunks authenticated and pinned by the commitment, so readers sharing a root never wait for each other. It checks every commitment and manifest, then streams the leaf's tensors with one forward cursor per file, skipping replaced tensors unread; each extra file adds one `maximumSegmentBytes` of IO scratch | `SSDHybridCheckpointStore+ChainRead.swift` (`openChain`, `streamChain`), `SSDBlockIndex.swift` (`chain`) |
| Parallel stage | On by default: each file's chunks that the restore takes are read ahead by one reader per file and authenticated concurrently (at most `parallelStageDepth = 4` chunks read but not yet copied per file; at most `maximumConcurrentOpens = min(8, cores / 2)` chunk opens per process). The importer still receives the same authenticated bytes in the same order, skipped chunks stay unread, and a failure surfaces at the chunk that caused it. The read-ahead adds `files × parallelStageDepth × 3 × maximumSegmentBytes` to the stage's IO scratch (a chunk's sealed bytes, the copy its open makes, and its plaintext). It is asked for only when the provider ledger has room for it and then for the destination peak on top; otherwise that stage runs sequentially with the smaller scratch, so the read-ahead causes a refusal or a reclaim only if memory changes between that check and the reservation. A balanced (coded) checkpoint's rows are decoded on up to `min(8, cores / 2)` threads, 1,024 whole rows at a time, straight into their staged pages (other destinations keep the ordered copies); each row's bytes depend only on its coded bytes, so the staged state is the same, and the wave's scratch is part of the import's decoder scratch. Staged pages are zero-fill-on-demand mappings when the serving pool's are (`DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS`). `DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE=0` keeps every stage sequential and the decode on one thread | `SSDHybridCheckpointStore+ChainRead.swift` (`streamChain`, `chunkPlans`), `SSDChunkPrefetcher.swift`, `SSDHybridCheckpointStore+Read.swift` (`ioScratchBytes`), `SSDPrefixCachePolicy.swift` (`parallelStage`); SDK `NativeCheckpointRowCodec.swift` (`CBv2NativeCheckpointRowDecoder`), `PagedCheckpointStorage.swift` (`rowTargets`) |
| Failure and recency | A failure retires the file in use only when no other request holds or awaits it; files built on a missing link are never candidates and age out. A hit or a new child refreshes the whole chain's in-memory recency (file mtimes follow the same-file coordination rule), and ready evidence prices a delta at its chain's bytes | `SSDHybridCheckpointStore+ReadAttempt.swift` (`readAttempt`), `SSDHybridCheckpointStore+Maintenance.swift` (`publishReady`) |

### Bounded shorter complete-checkpoint fallback

These rules apply to complete AR and native-block imports, not attention-block
suffix compaction. They do not raise capture/read caps or infer a shorter
checkpoint from a longer file.

| Contract | Bound / behavior | Code |
|---|---|---|
| Retry authority | At most one strictly shorter indexed endpoint after an authenticated import plan's typed `CBv2KVError.capacityExhausted`, a typed native-block pre-allocation reservation refusal, or the provider's pre-allocation destination-peak refusal | `SSDHybridCheckpointStore+Read.swift` (`stageTransfer`), `SSDHybridCheckpointStore+ReadAttempt.swift` (`readCheckpoint`) |
| No retry | AR allocation refusal without a native retirement receipt, initial scratch/host authority refusal, arithmetic overflow, unknown/generic allocation or post-materialization failure, policy, corruption, cancellation, close, epoch drift or same-ID replacement | `SSDHybridCheckpointStore+ReadAttempt.swift` (`ReadControl`, `readAttempt`), `SSDHybridCheckpointStore+Read.swift` (`readIsCurrent`) |
| First attempt | Existing candidate size/estimated-time and per-file plaintext limits remain unchanged; the new meter only records first-attempt reads and elapsed time | `SSDCheckpointReadBudget.swift` (`beforeRead`, `checkTime`) |
| Retry raw-byte ceiling | The original `maxReadBytes`, less the already-spent first manifest probe; the retry's own manifest probe and whole-file read share that remainder. Every header/framing span is charged before allocation/read, plus a conservative one-byte EOF allowance. Partial OS reads do not grant another allowance | `SSDCheckpointReadBudget.swift` (`beginRetry`, `beforeRead`), `SSDBlockStore.swift` (`readExactly`), `SSDBlockStore+Streaming.swift` (`readStreaming`) |
| Retry time checks | The original start plus `maxStageMillis`, including first-attempt work, file waits and refunds. Remaining time must also admit the candidate's existing estimated cost. Checks are cooperative, including awaited file-access/refund/native work: they do not impose a timer on those waits, preempt an OS/native operation, or guarantee return/cancellation at `maxStageMillis`. The original request cancellation remains authoritative; elapsed time is rechecked before further retry work and publication | `SSDCheckpointReadBudget.swift` (`beginRetry`, `checkTime`), `SSDHybridCheckpointStore+ReadAttempt.swift` (`readAttempt`) |
| Retirement and identity | Failed import/plan aliases unwind, scratch/native owners retire and the original host refund completes before another reservation. A cold result returns only after its attempt's host IO refund has completed. One continuous logical registration atomically changes file access; lifecycle invalidation cannot resurrect it or erase its replacement | `SSDHybridCheckpointStore+Read.swift` (`stageTransfer`), `SSDCheckpointStageReservation.swift` (`waitForRefund`) |

The pinned AR `CompleteCheckpointImportPlan.allocate` API may retain its charged
manifest on queued native retirement after capacity refusal. It exposes no
tracking discriminator or completion receipt, so this refusal remains cold;
provider host refund does not authorize a shorter attempt. Native-block typed
reservation refusals unwind synchronously. Plan-creation and provider destination
peak refusals retain the bounded retry. Future SDK changes must establish actual
retirement completion before expanding this authority. The successful shorter
file still requires full authenticated metadata, manifest, payload and EOF, then
ordinary native adoption. A staged endpoint alone is not a hit or saved usage.

## Identity binding

A block is readable only when every binding below matches; any mismatch,
parse or authentication failure deletes the file and is served as a cold miss
(`provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCache.swift`).

| Binding | Value | Code |
|---|---|---|
| `weightHash` | Verified SHA-256 aggregate of the live weights; absent ⇒ tier disabled (`weight_hash_unavailable`) | `SSDPrefixCacheFactory.swift` (`make`) |
| `promptContractId` | `PromptContractIdentity.compute(modelDirectory:)`; absent ⇒ tier disabled (`runtime_identity_unavailable`) | `provider-swift/Sources/ProviderCoreFoundation/PromptContractIdentity.swift` |
| `layoutEpoch` | `"cbv2-frozen-full-3\|native-fp\|<blockSize>\|<layerKindsDigest>"`, digest = SHA-256 of the canonical layer-kind list, hex prefix | `SSDBlockStore.swift` (`layoutEpoch(blockSize:layerKinds:)`) |
| `blockSize` | `CBv2BlockHasher.defaultBlockSize`, mirrored by `PrefixCachePolicy.blockSize`; value in [`../architecture/prefix-cache.md#block-hashing`](../architecture/prefix-cache.md#block-hashing) | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCachePolicy.swift` (`blockSize`) |
| `blockHashVersion` | `PromptContractIdentity.blockHashVersion`; value in [`../architecture/prefix-cache.md#block-hashing`](../architecture/prefix-cache.md#block-hashing) | `PromptContractIdentity.swift` |
| `keyFingerprint` | Fingerprint of the KEK in use | `SSDCacheEpochStore.swift` (`Binding`) |
| Epoch | Random per-model generation in `cache-epoch.json`; any binding drift (for example the legacy `cbv2-snap-2\|f16\|…` layout that `SSDCacheEpochStoreTests` rotates away) wipes the model's blocks and mints a new epoch before `ready` is advertised. A wipe that stops early leaves the invalidating record; whole-root maintenance still removes that model's due and over-budget files under it, and the next initialization repeats the wipe (`SSDCacheEpochStore.performUnloadedDestructiveChange`). Per-file removals (budget eviction, TTL expiry, corrupt-file drops, whole-root maintenance on loaded or unloaded roots) never rewrite the record, so the epoch and `nextSequence` continue across evictions, restarts and in-place model switches | `SSDCacheEpochStore.swift` |
| Complete checkpoint storage identity | Complete checkpoints bind `storage.pageSize`, `storage.segmentBytes`, `storage.maximumBufferBytes`, layer geometry/dtypes and, only when the non-parent tail policy is selected, `storage.segmentTailPolicy` (`bounded-quantum-v1`). The parent fingerprint is unchanged when `DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL` is unset or not `1`; checkpoints written under one segment layout are refused under the other. The SDK paged storage plan is built from the same pool config and `PagedKVGroup.planImport` rejects a mismatched staging layout (tail policy and quantum) as defense in depth | `provider-swift/Sources/ProviderCore/Inference/PrefixCache/CompleteCheckpointStorageIdentity.swift` |

### Pre-media multimodal prefix keys (default off)

`DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS` (default off) lets the provider derive
per-block keys for the text/system blocks that precede a multimodal prompt's
first media span (`EngineV2MediaPrefixCacheKeys.plan`,
`provider-swift/Sources/ProviderCore/Inference/EngineV2HybridPrefixIdentity.swift`).
This is a provider-internal proposal, not a format agreed with T4-MLX/T4-PLAT:
the landed T4-MLX chain uses its own media domain and extra key, and neither
side has shared golden vectors. `CBv2BlockHasher` otherwise folds the
media-bound `checkpointCacheSalt` into every block, so one changed image
invalidates the earlier text blocks too.

| Rule | Behavior | Code |
|---|---|---|
| Switch off | `plan` returns nil before validating or reading any array; parent media-bound keys are byte-identical | `EngineV2MediaPrefixCacheKeys.isEnabled`, `plan` |
| Block split | Whole blocks before `firstMediaTokenOffset` use the derived prefix scope; the block containing the first media token and every later block keep the caller's media-bound scope. Integer floor division: a block ending exactly at the first media offset is wholly pre-media; a media token inside block 0 yields no plan | `plan`, `MediaPrefixBlockKeyPlan.scope(blockIndex:mediaBoundScope:)` |
| Prefix scope inputs | Original non-empty tenant `cacheSalt` verbatim (never the media-bound salt; nil/empty fails closed with `missingTenantSalt`), `promptContractID`, block size and tokens, exactly as `darkbloom-block-chain-v1`. Causal vs bidirectional attention and pre-media prompt-position rows are plan metadata only and are not folded into the v1 block hashes | `plan` |
| Hashes | `prefixChainHashes` matches `CBv2BlockHasher` under the prefix scope and returns nothing for a prompt shorter than the prefix; `blockHash` selects the scope per block index. Media chunks get deterministic SHA-256 digests over kind, placement, evaluated embedding, DeepStack levels and the span's position rows; no pixels or tensor plaintext are retained | `MediaPrefixBlockKeyPlan`, `mediaChunkDigests` |
| Adoption status | Provider-side derivation only, NOT a shared cross-repo format: not interoperable with T4-MLX's landed `darkbloom-block-chain-v2-media` chain or T4-PLAT's HMAC media keys; no shared golden vectors, no production caller and no store lookup wiring. Do not enable with the SDK media flag until the shared contract lands; it does not change `cacheSalt` or `checkpointCacheSalt` | `EngineV2Bridge.mediaPrefixCacheKeyPlan`, [below](#environment-variables) |
| ZDR | Only the shared SSD-tier policy may derive or use the keys (`PrefixCacheSubmissionPolicy.allowsMediaPrefixCacheKeys == usesSSDTier`). A `memory_only` request keeps its cache off: the RAM-only tier refuses requests with out-of-band media, position or hybrid-media identity and remembers a refused out-of-band request so its donation is also refused even when the manifest has nil `mediaIdentity`. The provider stages every `memory_only` request before capture, when that ID is remembered; direct callers donating without staging must pass no out-of-band request fields | `EngineV2Bridge+CachePolicy.swift`, `MemoryOnlyCheckpointTier.swift` (`hasOutOfBandInput`, `donate`) |

## Environment variables

Names and effects only; defaults and parsing rules are in
[`configuration.md`](configuration.md). Installed launchd daemons receive only
the allowlisted variables in `passthroughEnvKeys`
(`provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift`). The cache
switches `DARKBLOOM_PREFIX_CACHE` and `DARKBLOOM_PREFIX_CACHE_MEMORY`, the
delta-checkpoint rollback `DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS`,
`DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE`,
`DARKBLOOM_SSD_KV_TTL_MODE`, `DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE`,
`DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS`,
`DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET`,
`DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION`,
`DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS`,
`DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR`,
`DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC` and the four SDK-read
`DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS`, `DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT`,
`DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX`, `DARKBLOOM_PREFIX_RECURRENT_PROMPT_END`
are on that list (forwarded at their exact values); the test-root and
persistent-key benchmark controls are not.

| Variable | Effect | Code |
|---|---|---|
| `DARKBLOOM_PREFIX_CACHE` | Process-wide kill switch for the tier (`environmentFlag`) | `PrefixCachePolicy.swift` (`isEnabled`) |
| `DARKBLOOM_PREFIX_CACHE_DISK_GB` | Box-wide disk budget override | `PrefixCachePolicy.swift` (`ssdDiskBudgetBytes`) |
| `DARKBLOOM_PREFIX_CACHE_STATS_INTERVAL_SECS` | Cadence of the local stats line and typed per-store heartbeat snapshot; `0` disables both | `PrefixCachePolicy.swift` (`statsIntervalSecs`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS` | Sliding TTL; can only shorten `maxTTLSeconds` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCachePolicy.swift` (`ttlSeconds`) |
| `DARKBLOOM_SSD_KV_TTL_MODE` | `sliding` (default) or `fixed`: a hit no longer extends how long an entry is reused, on `kv3` and on a pair's records (`DARKBLOOM_CLUSTER_PREFIX_SSD_TTL_MODE` on the rank). Forwarded to the launchd provider job | `SSDPrefixCachePolicy.swift` (`ttlMode`), `ClusterPrefixCacheSettings.swift` (`rankSwitches`) |
| `DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE` | Default off. On: a heartbeat omits the five `prefix_cache_*` advertisement fields when the snapshot equals the one last sent on that connection; the first heartbeat after registration, any change and at least every 60 s send them in full (registration is never coalesced). Off sends the full snapshot on every heartbeat byte for byte as the parent. The send is recorded only after transport confirms the frame, so a failed write leaves the next heartbeat full. Rollback: unset or `0`. Read at `ProviderState` creation; forwarded at its exact value by the LaunchAgent | `PrefixCacheAdvertisementCoalescer.swift` (`isEnabled`, `decision`, `recordHeartbeatSent`), `CoordinatorClientState.swift` (`prefixCacheHeartbeatAdvertisement`), `CoordinatorClient+Registration.swift` (`buildHeartbeatFrame`) |
| `DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS` | Default off. Provider-side derivation proposal only, not interoperable with T4-MLX's landed media chain or T4-PLAT's keys; no shared golden vectors; unwired. On: whole blocks before the first media span hash as v1 under the non-empty tenant `cacheSalt` (nil/empty fails closed), blocks from the first media span keep the media-bound scope; attention contract and pre-media positions are metadata only, not folded into v1 hashes; provider-internal `darkbloom.media-content.v1` descriptor validates raster byte count and metadata bounds. `memory_only` never derives or uses them. Rollback: unset or `0`. Forwarded at its exact value by the LaunchAgent | `EngineV2HybridPrefixIdentity.swift` (`EngineV2MediaPrefixCacheKeys`), `EngineV2Bridge+PrefixCache.swift` (`mediaPrefixCacheKeyPlan`) |
| `DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS` | Default off. On: `publishReady` announces the full fresh durable anchor set for the prompt chain (bounded 16, earliest + deepest 15, deduped within one request); off keeps the parent positions-driven announcement. Not a ReadyDedupe toggle; with it on, unchanged lower anchors may still be re-announced across requests. Rollback: unset or `0`. Read at store construction; forwarded at its exact value by the LaunchAgent | `SSDPrefixCachePolicy.swift` (`readyFullAnchors`), `SSDHybridCheckpointStore+Maintenance.swift` (`publishReady`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR` | Default off. On: an unmeasured SSD hit carries `0.0` ms and is emitted at the sequencer's conservative `>= 1.0` ms floor (synthetic lower-bound evidence); off keeps parent behavior (receipt dropped). Rollback: unset or `0`. Read at usage-signal construction; forwarded at its exact value by the LaunchAgent | `SSDPrefixCachePolicy.swift` (`ssdHitStageFloor`), `EngineV2RequestUsageSignal.swift` |
| `DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET` | Default off; read while `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW` is off. On: one root-wide in-process token bucket and novel-write reserve shared by every store on the ledger root (up to three slots), with the largest requested reserve fraction; off keeps per-store buckets as the parent. Rollback: unset or `0`. Forwarded at its exact value by the LaunchAgent | `SSDPrefixCachePolicy.swift` (`sharedWriteBudget`), `SSDWriteRootBudget.swift` (`SSDWriteSharedBudgetRegistry`), `SSDHybridCheckpointStoreFactory.swift`, `SSDPrefixCacheFactory.swift` |
| `DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION` | Default off. On: complete-checkpoint advisory admission reserves serialized on-disk bytes (header, framing, tags) matching the authoritative charge; off keeps parent plaintext-byte admission. Rollback: unset or `0`. Forwarded at its exact value by the LaunchAgent | `SSDPrefixCachePolicy.swift` (`exactBudgetAdmission`), `SSDHybridCheckpointStore+Write.swift` |
| `DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC` | Default on (`0`, `false`, `no`, or `off` disables). Complete-checkpoint prefix digests stream the domain tag, token count and token bytes into HMAC-SHA256 in bounded 4 KiB token batches instead of building a whole-prefix message buffer, and an MTP `assistantTokens` checkpoint segment is filled directly for its requested byte range instead of building the whole tensor then slicing. Both paths return the exact bytes of the parent paths, so stored files, manifests, digests, tags and restored state are interchangeable and no cache identity changes. Rollback (`0`/`false`/`no`/`off`) restores the parent buffer-and-append code paths. Read at store construction; forwarded at its exact value by the LaunchAgent. Measured CPU microbenchmark and canary plan: `SSDCheckpointFastCodecBenchmarkTests` (`DARKBLOOM_SSD_FAST_CHECKPOINT_BENCHMARK=1`), parity tests in `SSDCheckpointFastCodecTests` | `SSDPrefixCachePolicy.swift` (`fastCheckpointCodec`), `SSDLookupKeys.swift` (`streamingCheckpointPrefixDigest`), `SSDHybridCheckpointEnvelope.swift` (`fastTokenTensorBytes`), `SSDHybridCheckpointStore.swift` (`fastCheckpointCodec`), `SSDHybridCheckpointStoreFactory.swift`, `SSDHybridCheckpointStore+Write.swift`, `SSDHybridCheckpointStore+ChainRead.swift` |
| `DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS`, `DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT`, `DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX`, `DARKBLOOM_PREFIX_RECURRENT_PROMPT_END` | SDK-read switches (T4-MLX), default off; forwarded verbatim by the LaunchAgent so installed service matches foreground. At this branch's pinned SDK `6792d23b`, `RECURRENT_PROMPT_END` has the known prompt-end `chunkGrid` issue while on; leave it off until integration bumps `libs/mlx-swift-lm` to reviewed head `cd4407e1` or newer (which fixes it). Rollback: unset or `0` | linked mlx-swift-lm SDK (`BlockHasher.swift`, `CBv2Contracts.swift`, `HybridPrefixCache.swift`), `LaunchAgent.swift` (`inferencePassthroughEnvKeys`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY` | Daily write cap; `0` = unlimited | `SSDPrefixCachePolicy.swift` (`maxWriteBytesPerDay`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_MIN_EFFECTIVE_TOKENS` | Adoption-benefit floor (raise-only against the long-hybrid floor) | `SSDPrefixCachePolicy.swift` (`minEffectiveTokens`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MB` | Max staged bytes per adoption; when set, also overrides the large- and elevated-memory complete-checkpoint defaults | `SSDPrefixCachePolicy.swift` (`maxStageBytes`, `completeCheckpointMaxStageBytes`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MS` | Max estimated staging time; when set, also overrides the large- and elevated-memory complete-checkpoint defaults | `SSDPrefixCachePolicy.swift` (`maxStageMillis`, `completeCheckpointMaxStageMillis`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_WINDOW_SIDECAR` | Enables writing window sidecar files (format only) | `SSDPrefixCachePolicy.swift` (`windowSidecarEnabled`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_STRICT_FSYNC` | fsync every block write (GCM auth otherwise catches torn writes) | `SSDPrefixCachePolicy.swift` (`strictFsync`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS` | A negative value writes complete checkpoints whole instead of as [deltas](#delta-complete-checkpoints) | `SSDPrefixCachePolicy.swift` (`incrementalCheckpoints`) |
| `DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE` | Off by default; affirmative (`1`, `true`, `yes`, `on`) enables. When on, a repeated un-staged duplicate donation of an unchanged durable complete checkpoint reuses the metadata-only identity proof recorded by a previous full duplicate validation instead of decrypting the file again. Only a successful `validateDurableCheckpoint` populates the bounded (128 entries) store cache; staging reads, fresh writes and failed validations never do, an identity mismatch (device, inode, size, mtime or ctime) forces full validation again, and a delta is cached only with its non-nil parent chain and requires the same fresh parent chain at lookup. The cache is cleared on close, scan, removal and retirement, while an epoch mismatch rejects a cached proof. Off (unset or any other value) keeps full reauthentication for every duplicate; non-complete donation paths are untouched. Forwarded to the launchd provider job | `SSDPrefixCachePolicy.swift` (`duplicateIdentityCache`), `SSDHybridCheckpointStore+DuplicateValidation.swift`, `SSDHybridCheckpointStore+Write.swift` |
| `DARKBLOOM_PREFIX_CACHE_SSD_PINNED_RECOVERY_SCAN` | Default on (`0`, `false`, `no`, or `off` disables). The startup recovery scan and orphan-temp sweep enumerate through pinned no-follow directory descriptors and read DBK3 headers with `openat`, keeping the parent TTL, corrupt-drop, temp-sweep and delta-parent-pairing semantics; rollback (`0`/`false`/`no`/`off`) restores the parent Foundation scan untouched. Forwarded at its exact value by the LaunchAgent | `SSDPrefixCachePolicy.swift` (`pinnedRecoveryScan`), `SSDHybridCheckpointStore+Maintenance.swift` (`scanOnDisk`), `SSDRecoveryPinnedScanner.swift` |
| `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION` | Default on for donors on non-native-tracked engines, seeded or not (`0`, `false`, `no`, or `off` disables): the donor's response ends before its complete checkpoint is durable, except on Nemotron Super and on a native-tracked engine ([write queue](#size-and-eviction-rules)); capacity is still released at retirement. Forwarded to the launchd provider job. Each request that retires at least 1 ms after its answer is [marked](telemetry-schema.md#provider-early-terminal) with that time, in the provider log only; the 1 ms floor is a timing heuristic (below the table) | `SSDPrefixCachePolicy.swift` (`terminalBeforePublication`), `EngineV2Bridge+Submission.swift`, `EngineV2Bridge+PrefixCacheTelemetry.swift` (`noteRetirementAfterTerminal`) |
| `DARKBLOOM_PREFIX_CHECKPOINT_GENERATED` | Affirmative (`1`, `true`, `yes`, `on`, trimmed any case): opt-in terminal generated-token complete checkpoints and ready-receipt proof extension (see [complete payload](#complete-checkpoint-payload)); off by default. Part of the complete-checkpoint numerics identity: an on value changes `numericsFingerprint`, so a switch-off process does not restore terminal checkpoints written while it was on (unset or off adds nothing, leaving the parent identity unchanged). Forwarded to the launchd provider job. Qualification gates remain open | `SSDPrefixCachePolicy.swift` (`terminalGeneratedCheckpoint`), `PrefixCachePolicy+CheckpointIdentity.swift` (`completeCheckpointIdentity`), `SSDHybridCheckpointStore+Maintenance.swift` (`extendReadyReceipt`), `PrefixCacheEvidenceSequencer.swift` (`handleReady`) |
| `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL`, `DARKBLOOM_PREFIX_CACHE_TEST_ROOT` | Permit an in-memory KEK fallback and an isolated payload root; an accepted test root normally forces an ephemeral key. A release build does not honor either from its process environment (`SSDPrefixCacheFactory.sanitizedProcessEnvironment`), and its `darkbloom` refuses to start while either is set (`PrefixCacheTestEnvironmentGate`); debug builds and builds compiled with `-Xswiftc -DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV` honor them, and explicit in-process `environment:` dictionaries work in every build | `SSDPrefixCacheFactory.swift` |
| `DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY` | Exactly `1` requests the normal persistent KEK within an accepted test root; benchmark-only and not forwarded to LaunchAgents; a release build refuses to start while it is set, as for the two keys above | `SSDPrefixCacheFactory.swift` (`forceEphemeralKey`) |
| `DARKBLOOM_DEBUG_CACHE_KEY_FILE` | DEBUG builds only: the persistent KEK source for qualification of an ad hoc signed build without a keychain access group; ignored by release builds, not forwarded to LaunchAgents | `SSDDebugCacheKeyFile.swift` (`load`), `SSDCacheKeyMaterial.swift` (`defaultPersistentLoader`) |

The early-terminal marker of `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION`
([event and log line](telemetry-schema.md#provider-early-terminal)) marks a
request that retires at least 1 ms after its answer. That floor is a timing
heuristic, not the engine's decision: a request that wrote no checkpoint retires
before its terminal, but on a busy provider the event pump can take longer than
1 ms to resume after that retirement, so such a request can be marked too, and
its log line still mentions a checkpoint publication. The mark exists only in
the provider log (the `engine_health` event never leaves the provider), so an
A/B of the flag must read provider logs, or add a telemetry field first.

`PrefixCacheTestEnvironment.honoredInThisBuild` accepts test settings from the
process environment only in debug builds or builds compiled with
`DARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV`. `SSDPrefixCacheFactory` also accepts
explicit dictionaries from benchmark code in any build. Both paths use the
same `DeveloperSwitch` names.

An isolated restart benchmark sets `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL=1`
to enable `DARKBLOOM_PREFIX_CACHE_TEST_ROOT`, then sets
`DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY=1` to attempt the normal
Secure Enclave/Keychain KEK.
The allowance still permits an ephemeral fallback, so the benchmark session's
`requirePersistentKey` defaults to true and refuses an actual ephemeral complete
store. `CacheSnapshot.keyMode` reports the observed key mode. No key bytes are
written into the test root (`EngineV2Factory+BenchmarkSession.swift`,
`SSDCacheKeyMaterial.swift`). Restart requires a new OS process; see
[benchmark validation](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/developer/test.md#resident-prefix-benchmark-validation).

The standalone benchmark can instead select an isolated persistent hierarchy with
paired `--persistent-test-namespace UUID` and `--persistent-test-access-group GROUP`
options. The UUID derives a unique enclave label and wrapped-KEK service/account;
the concrete access group remains subject to ordinary entitlement enforcement.
This requires explicit persistent-key SSD mode and an affirmative isolated-root
context. Invalid or partial selection refuses before model/config/root/native/key
work. Existing symlink ancestors of candidate and protected cache roots are
resolved even when the final directories do not exist; dangling links, loops and
raw traversal refuse. No root is created by that validation.

Namespaced key failure cannot fall back to an ephemeral key. Omitting the namespace
preserves the existing production selection and fallback behavior. Reports record
namespace, selectors, isolated root and observed key mode without key bytes. This
seam applies only to the standalone benchmark: the full provider loop still has a
separate default attestation path. The [namespace validation report](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/reports/2026-09-06-persistent-ssd-test-namespace.md)
records source/fixture coverage; actual signed persistent restart remains unproved.

## Size and eviction rules

All constants are code constants of `SSDPrefixCachePolicy` and
`PrefixCachePolicy`; the env variables above may narrow some of them.

| Rule | Constant | Code |
|---|---|---|
| Disk budget | Default `max(1, (volumeFree + existingCacheBytes) / 2)`, with no fixed ceiling, re-evaluated during enforcement across all models; `existingCacheBytes` is the cache bytes tracked under the root by the last whole-root pass (published block files plus live non-stale temp files; a write not yet on disk is not counted), so the budget does not shrink as the cache fills. Unknown free space uses `fallbackSSDDiskBudgetBytes = 20 * 1_073_741_824` (20 GiB); a valid positive environment override wins verbatim. The separate low-disk write stop still applies. | `PrefixCachePolicy.swift` (`ssdDiskBudgetBytes`) |
| Eviction order | LRU by last hit across the whole `kv3/` root; eviction is `unlink` + index removal | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDBlockIndex.swift` |
| Active-store victim selection | Linear oldest probe with lexicographic tag tie-break. A successful first retirement needs no snapshot. Busy or undeletable candidates fall back to one snapshot taken after the first attempt, excluding that tag, that yields the same order from a binary heap: O(n) to copy and build, O(log n) per candidate tried. External-removal reconciliation stops the pass so the budget can recheck usage. A closed store is never reopened: a pass makes no attempt in a store closed when it starts, and ends at the first attempt that frees nothing once the store has closed. Other refusals (unsafe root, lost or unreadable epoch record) do not end the pass. | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDOwnedEntryRetirement.swift` (`evictOldest`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDBlockIndex.swift` (`oldestFirstSnapshot`) |
| Maintenance sweep | `SSDWholeRootMaintainer`, `intervalSeconds = 60`, after each attention write-behind job (one donation's blocks), and on the complete-checkpoint write path at most once per 5 s per root (`SSDWritePathMaintenanceGate`, `SSDHybridCheckpointStore+Write.swift`; per-write `SSDDiskBudget.enforce` still runs every job): TTL expiry, budget eviction, crash-temp cleanup. A readable DBK3 header is each file's ownership proof. A pass remembers each readable header with the file's `lstat` identity (device, inode, size, modification and status-change times) and parses again only new, changed or unreadable files, including files a hit touched. Before it reuses a remembered file, the pass makes the header read's directory checks once for that file's fanout (`fanoutPassesReadChecks`). A failed read is never remembered, because it can fail outside the file. | `SSDPrefixCacheFactory.swift` (`startWholeRootMaintenance`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDWholeRootMaintainer.swift` (`readableHeaderIdentities`, `fanoutPassesReadChecks`) |
| TTL | `defaultTTLSeconds = 1800`, `maxTTLSeconds = 1800`, sliding on hit. With `DARKBLOOM_SSD_KV_TTL_MODE=fixed` no hit or reuse refreshes an entry's index recency, its mtime or a parent's recency, so no file is reused more than `ttlSeconds` after it was written and budget eviction follows write order. Removing an expired file is conditional (a sweep, open or eviction that reaches it on the accessible selected volume, with no lease on it) and has no deadline; a delta whose parent expired first is never a candidate (`SSDPrefixCachePolicy.ttlMode`). A complete checkpoint's file mtime, which restart scans and whole-root maintenance read, lags its last hit by up to `ttlSeconds / 30`. If every hit overlaps another request, as with simultaneous bursts, no hit refreshes it. Whole-root TTL expiry of a loaded store's file therefore checks the store's index under the file lease: a file hit within the TTL stays, and its last hit becomes its mtime. A restart scan before that sweep (`intervalSeconds = 60`) still ages the file from the old mtime, and whole-root budget eviction orders files by mtime. A stage counts only entries within their TTL on both tiers (`SSDBlockIndex.longestFreshRun`, `chain(tag16:now:ttlSeconds:)`), so an expired entry is not reused before maintenance removes its file. After a switch from `sliding` to `fixed`, an entry's fixed age counts from its last recorded hit (its mtime), not from its write. Raising either needs the sign-off recorded in `docs/threat-model.yaml` (T-041, SEC-035) | `SSDPrefixCachePolicy.swift` |
| Cleanup limits (one Mac) | Removal is best effort; a TTL bounds reuse, not the time a file is removed. Two provider processes on one `kv3` root are not excluded from each other: in an update's restart overlap each build can remove the other's files at its start (lost reuse; the new build's TTL still bounds what stays). Whole-root maintenance does not start when the pinned volume is missing at serve start, so files on a volume that returns wait until a model's store opens again. A timestamp in the future (a clock set ahead, then corrected) keeps an entry reusable and on disk for the size of the skew. A file whose unlink failed after its index entry went waits for whole-root maintenance; a correctly named file whose header cannot be read is not removed by it. A `memory_only` request has the cache off at submission; the stores' refusal of memory-only receipts is not a second gate, because with the cache off no receipt is made | `SSDPrefixCacheFactory.swift`, `SSDWholeRootMaintainer.swift`, `EngineV2Bridge+Submission.swift` |
| Daily write cap | `writeThroughBytesPerDay` (4,000 GB). While new checkpoints can wait in memory (`SSDHeldFiles.isActive`), and with the same switch on Macs under 96 GB (`SSDHeldFilesPolicy.minimumPhysicalBytes`), where they never wait: a quarter of the cache disk's capacity, at most 240 GB (`defaultMaxWriteBytesPerDay(diskCapacityBytes:)`; 240 GB when the size is unknown), one budget for all models, with its own ledger `kv3/.write-budget-default`. An owner's value replaces both and keeps `kv3/.write-budget` (`CacheStorage.writeLimits`). With `DARKBLOOM_PREFIX_CACHE_SSD_WRITE_ORDER` on, a burst is `writeBurstFraction` (25%) of a day and `SSDWritePriority` decides who may spend a bucket that runs low | `SSDPrefixCachePolicy.swift`, `SSDWritePriority.swift`, `CacheStorage.swift`, `SSDWriteRateLimiter.swift` |
| Complete-checkpoint repeat reserve | Demand gate first: a not-yet-durable checkpoint is written only when the coordinator's `cache_repeated_prefix_tokens >= minEffectiveTokens` or the local `SSDCheckpointDemand` history has seen the tag within the cache TTL; otherwise it settles `skipped_novel` with no bytes written and no write budget charged. For Gemma 4 26B the hint must also reach the checkpoint's own position if that is at most 4,096 tokens (`SSDPrefixCachePolicy.coveredWritesMaxPosition`; `DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES`, on by default; `0` turns it off). Without a hint (older coordinator, standalone/local serving) the legacy write-every-checkpoint behavior stays (`SSDCheckpointDemand.admitsWrite`, `SSDHybridCheckpointStore.donationWritePolicy`). With `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES` on (the default since 0.10.20; `0` turns it off), a request that declares tools or whose messages hold an assistant or tool turn also passes the gate, so a conversation's next turn can restore its first request's checkpoints (`FollowUpCheckpointAdmission`); those writes stay novel. Admitted novel checkpoint tags use a 90% burst/refill sub-budget. A checkpoint whose own position is covered by the authenticated `cache_repeated_prefix_tokens` hint, or whose tag was observed again locally within the cache TTL, can use the full shared budget. Merely satisfying the donation floor does not classify a deeper unique extension as repeated. Both debit the original total cap; unlimited mode stays unlimited. The 4,096-entry volatile tag history is an admission input as well as a priority signal; the first un-staged duplicate of a durable checkpoint authenticates the whole file, and when `DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE` is affirmative a later duplicate of the same unchanged file reuses that validation's metadata-only identity proof (off, the default, authenticates every duplicate); every duplicate bypasses both the gate and write consumption. Novel-share exhaustion reports `write_priority_limited`; total-budget exhaustion remains `write_rate_limited`. | `SSDCheckpointDemand.swift`, `SSDHybridCheckpointStore+DemandAdmission.swift`, `SSDHybridCheckpointStore+Write.swift`, `SSDHybridCheckpointStore+DuplicateValidation.swift`, `SSDWriteRateLimiter.swift` |
| Write-budget admission outcomes | Each admission decision records one fixed provider-local reason: token-bucket exhaustion (`token_bucket_exhausted`), novel-write reserve (`priority_limited`), rolling-day ledger cap (`ledger_cap_exhausted`), ledger flock contention (`ledger_contended`) or ledger I/O/integrity/unavailable (`ledger_unavailable`); `admitted` counts accepted outer decisions. The wire donation outcome remains `write_rate_limited`/`write_priority_limited` for coordinator compatibility. `DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET` (default off) shares one `SSDWriteRootBudget` total bucket and the largest requested novel reserve per ledger root across slots; off keeps each store's own full-day bucket. `DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION` (default off, opt-in) reserves serialized on-disk bytes at complete-checkpoint advisory admission; off keeps parent plaintext-byte admission | `SSDWriteBudget.swift` (`admitDetailed`, `SSDWriteAdmissionMetrics`), `SSDWriteRateLimiter.swift`, `SSDWriteRootBudget.swift` (`SSDWriteSharedBudgetRegistry`), `SSDHybridCheckpointStore+Write.swift` |
| ReadyV2 announced anchors | Default: parent behavior announces only the boundaries the request committed (`positions`) accumulated in `ReadyReceipt.anchors`, ignoring empty `positions`. With `DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS` (default off, opt-in) an SSD complete store also announces the full currently fresh durable anchor set for the prompt chain: each lookup offset must be indexed, be a regular safe file, and have its chain fresh and within both the read-byte and stage-time caps. Anchors are ascending with the deepest as `finalAnchor`; more than 16 fresh anchors keeps the earliest shared checkpoint plus the deepest 15. Within one request, an unchanged bounded set is not re-sent (`ReadyReceipt.announcedAnchors`). This is not a ReadyDedupe implementation: unchanged lower anchors may be re-announced across requests while the flag is on | `SSDHybridCheckpointStore+Maintenance.swift` (`publishReady`, `parentReady`) |
| Complete-checkpoint maintenance | Per-file removals run under the store's `removalLock` (`performIndexedRemoval`): unlink plus index and accounting update, serialized with other removals, refused once the store is closed or no longer owns its epoch. Whole-root external deletion reconciles missing index entries before the barrier lifts. Targeted eviction and corrupt-file removal update only their known index entries, avoiding a full filesystem scan per victim. No per-file removal rotates the model epoch; the coordinator learns of a removed checkpoint through the next lookup miss, or a hit at a shorter boundary, on that provider. A reader that finds its file gone reports `miss_absent` without counting corruption. Whole-root maintenance brackets a removal only through a registered store that still owns its root (`ownsEvictionRoot`); if every registered store for the root is closed or disowned it uses the unloaded-root path, so TTL expiry and budget eviction never wait for a disowned store to close. | `SSDHybridCheckpointStore+Maintenance.swift`, `performExternalDestructiveChange`, `reconcileExternalRemovals` |
| Owned retirement coordination | Capacity/TTL and active-owner whole-root retirement acquire the store removal lock, validate the durable epoch/binding and try the exclusive per-file lease without waiting. A busy renamed-but-not-indexed file, or one a stage is reading, is skipped; its writer commits the index before releasing that lease. TTL retirement passes `unusedSince = now - ttlSeconds`: an entry whose in-memory last hit is newer stays, and that hit is written as its mtime unless the mtime is already as new; the budget pass then orders such survivors by that mtime. Survivor identity and sequence are unchanged. A batch is retired `SSDOwnedEntryRetirement.filesPerSlice = 16` files per hold of the removal lock and epoch barrier, so a submit-thread lookup or a donor's index publication waits on slice-length holds rather than a whole TTL or budget sweep. Each hold rechecks ownership, and a refusal ends the batch. | `SSDOwnedEntryRetirement.swift` (`remove`, `removeInSlices`), `SSDCacheEpochStore.performOwnedRetirement`, `SSDDiskBudget.retireActiveEntries`, `SSDWholeRootMaintainer.swift` (`maintain`) |
| Epoch record read failure | Owned retirement and whole-root rotation reread the persisted record first. A failed no-follow parent open, status probe, descriptor stat or read (EACCES, EIO, EBUSY and the like) proves nothing about the record: that operation is refused, nothing is written, the first such failure after a successful read is logged, and the store keeps its epoch; the next owned operation rereads and proceeds once the record matches. Sequence issue also refuses without disowning. Confirmed absence (the record is replaced by rename, never unlinked), an unsafe parent, an observed symlink, directory or other non-regular entry, or a read record that is unparseable, oversized or names another schema, epoch or binding disowns the store permanently. Disown clears the in-process ledger only if the current generation is still the disowned one (`EpochLedger.clearIfCurrent`), so a concurrent fresh initialization is never clobbered. | `SSDCacheEpochStore.swift` (`performOwnedRetirement`, `performOwnedDestructiveChange`, `clearIfCurrent`), `SSDNoFollowIO.swift` (`checkedRegularFileStatus`, `openRegularFileForReading`) |
| Low-disk write stop | `lowDiskFloorBytes = lowDiskAbsoluteFloorBytes = 20 * 1_073_741_824` (20 GiB), independent of total disk capacity; reads continue; ENOSPC starts `enospcCooldownSeconds = 600` | `SSDPrefixCachePolicy.swift` |
| Payload/staging cap | `defaultMaxStageBytes = 1024 * 1_048_576`; `defaultMaxStageMillis = 1000` at `conservativeStageBytesPerSecond = 1_500_000_000`. Complete checkpoints on Macs with at least `largeMemoryThresholdBytes = 48 << 30` physical memory default to `largeMemoryCompleteCheckpointStageBytes = 7168 * 1_048_576` and `largeMemoryCompleteCheckpointStageMillis = 15_000`; a full-size file estimates about 5 s at the planning rate, so the byte cap binds. Macs with at least `elevatedMemoryThresholdBytes = 128 << 30` can opt in with `DARKBLOOM_PREFIX_CACHE_SSD_ELEVATED_STAGE=1` to `elevatedMemoryCompleteCheckpointStageBytes = 16 * 1_073_741_824` (16 GiB, enough for a ~15 GiB 400K Qwen4-35B-A3B checkpoint with MTP) under the same 15 s cap, which estimates about 11.5 s at the planning rate, so the byte cap still binds; a restore reserves its destination bytes on the shared ledger and stays cold when they do not fit. Both caps gate capture and read. Measured Qwen 3.8 MTP checkpoint files grow about 76 KB per token over a 154 MB base ([publication cost](../reports/2026-09-05-ssd-prefix-cache-model-check.md#publication-cost-and-memory)), so on the 4,096-token prefill grid 1 GiB fits 8,192 restored tokens and 7 GiB about 94,000. Explicit settings win where the process receives them; the daily write cap is unchanged | `SSDPrefixCachePolicy.swift` (`completeCheckpointMaxStageBytes`), `SSDHybridCheckpointStoreFactory.swift`, `SSDHybridCheckpointStore.swift` (`acceptsCheckpoint`) |
| Attention donation floor | `prefixTokens > adoptionBoundTokens + minEffectiveTokens`, whole blocks only; `defaultMinEffectiveTokens = 1024`, raised to 1_536 for `.frozenFullReplay` with bound ≥ 25_600 | `SSDPrefixCache.swift` (`donate`), `PrefixCachePolicy.swift` |
| Write-behind queue | Attention blocks: `writeQueueMaxJobs = 6` jobs may wait behind the one being written, and their host bytes must fit `max(writeQueueMaxBytes, maxStageBytes + writeQueueSlackBytes)`, with `writeQueueMaxBytes = 512 * 1_048_576` and `writeQueueSlackBytes = 256 * 1_048_576` (1,280 MiB at the default stage cap). The job being written leaves both counts. Overflow drops the donation as `write_queue_full` | `SSDPrefixCachePolicy.swift`, `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDWriteBehind.swift` (`submitWithResult`), `SSDPrefixCache.swift` (`init`) |
| Complete-checkpoint write queue | At most `writeQueueMaxJobs` unsettled checkpoint jobs, the one being written included; another settles `write_queue_full`. There is no queued-byte cap: a queued job references donor state that stays charged to the engine admission ledger until the donor's checkpoints settle, and a process-memory-owner or diffusion-layout donation first reserves `ioScratchBytes` (`maximumProviderScratchBytes = 20 << 20`) of host I/O in the process ledger, settling `host_memory_unavailable` when refused. The engine delivers the donor's terminal after its checkpoints settle when early terminal is disabled, so a write backlog delays stream end instead of dropping the checkpoint. With `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION` (default on; `0`/`false`/`no`/`off` disables), a donor's terminal on a non-native-tracked engine comes first: the bridge submits it with a retirement acknowledgement and releases the KV reservation, service allowance and staging only at retirement, after the write settles. A follow-up that arrives before then can't use this checkpoint yet: it restores an earlier one, if any, and prefills the rest. Every Nemotron Super donor and every donor on a native-tracked engine (GLM-5.3-Flash, MiMo V2.6), whose loop ignores the request's early-terminal flag, still get their terminal after their checkpoints settle. An engine ID stays fenced until then, so a seeded request that ends first names its random stream (`CBv2SamplingParams.randomStream`) instead of reusing a stable engine ID; Super's binding answers only after the request's cleanup, so its bridge never sets the flag (`NemotronSuperLocalBridgeBuilder.swift`) | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDHybridCheckpointStore+Write.swift` (`donate`, `prepareWriteJob`), `SSDHybridCheckpointStore.swift` (`init`), `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/EngineLoopV2.swift` (`retire`, `finishRequest`) |
| Staging RAM | Reserved per staged entry in `GlobalKVCacheBudget`; the engine keeps its full slot grant | `provider-swift/Sources/ProviderCore/Inference/Memory/GlobalKVCacheBudget.swift` |

The production factories attach one persistent, root-wide rolling-day accounting
domain through `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDWriteBudget.swift`.
Its 25 hourly buckets retain each charge for at least 24 hours, with up to one
extra hour of conservatism at bucket boundaries. Cache reconstruction and process
restart do not replenish this budget. In-process callers sharing one ledger inode
serialize via a process-wide registry lock, advisory checks (`consume: false`)
serve from a short-TTL in-memory rolling-hour snapshot after stat verification
(zero `flock` or disk reads), cross-process coordination uses bounded-retry
`flock`, and `F_FULLFSYNC` barriers are coalesced outside both locks (1 s cadence
or 512 MiB dirty threshold) while preserving exact hourly accounting and
fail-closed corruption/symlink checks. Charges
precede writes and are not refunded on failure or eviction. Attention blocks,
window sidecars and complete checkpoints charge their complete serialized DBK3
size, not just plaintext. An attention donation of several blocks reserves their
summed size in one charge before its first block is written, so its blocks share
one durable ledger update instead of one `F_FULLFSYNC` each. When that charge is
refused, for example near the cap or while another writer holds the ledger, each
block is charged before its own write instead, so the leading blocks that fit are
still written. Blocks skipped after a donation's charge stay charged, like a
failed write (`SSDWriteBehind.chargeWholeDonation`).
Exhaustion reports `write_rate_limited`; existing cache
reads remain available. Corrupt or inaccessible accounting fails closed rather
than restoring a full allowance. The ledger records only time buckets and byte
counts, never cache keys, tokens or model identifiers.

This bounds application cache-file writes, not total physical SSD wear: filesystem
metadata, the small accounting ledger, swap and device write amplification are
outside that byte count. Existing writes from before the ledger was installed
cannot be reconstructed from the surviving cache files because eviction deletes
history. The first installation starts a new accounting window.

## Per-family reuse capability

Complete-store selection uses the effective loaded serving model and resolved
backend in `EngineV2SlotFactory+CompletePrefixCache.swift`
(`prepareCompletePrefixCache`). The ordinary attention-block codec separately
uses `CBv2PrefixReuseCapability.derive`; its replay strategy does not govern
complete checkpoint restoration. These are source eligibility gates, not an
exact-artifact release validation claim.

| Family (`model_type`) | Complete payload | Supported backend | Cache built when |
|---|---|---|---|
| GPT-OSS (`gpt_oss`) | Historical full/window attention | Native contiguous or segmented paged | Loaded historical capability, observed native attention map and verified identity |
| Gemma 4 (`gemma4`, `gemma4_text`) | Historical full/window attention | Native contiguous or segmented paged | Effective text target has historical capability and observed native types; normal stateless assistant is compatible; vision requests still stage cold |
| Qwen 3.5/3.8 dense (`qwen3_5`) | Full KV, recurrent state and optional typed MTP | Native contiguous or segmented paged | Supported floating/affine embedding typing, full owners and verified complete codec/storage identity |
| Qwen 3.5/3.6 MoE (`qwen3_5_moe`) | Same recurrent complete codec | Native contiguous or segmented paged | Same gate as dense Qwen |
| Selected Nemotron 3.5 Lightning (`nemotron_h`) | Native attention KV, Mamba convolution/FP32 SSM state, and optional shifted trusted MTP history | Native contiguous or segmented paged target | Exact Lightning model ID, loaded native types, complete checkpoint identity and typed Nemotron assistant codec when MTP is active |
| Qwen3-VL MoE (`qwen3_vl_moe`) | Unsupported | No paged capability | No complete store (`unsupported_layout`) |
| MiMo V2.6 (`mimo_v2`) | Asymmetric full/window target KV and optional trained-head checkpoint state | Native contiguous, text-only profile | Explicit MiMo COMPLETE-prefix opt-in, enabled model cache policy, exact loaded/store/process binding and observed native geometry; media profiles decline this checkpoint path |

MiMo's dedicated factory uses `EngineV2SlotFactory+MiMoPrefix.swift`, rather
than treating its generic prefix capability as supported. The complete storage
identity binds separate key/value widths and the actual active assistant codec
(`CompleteCheckpointStorageIdentity.swift`). `SSDHybridCheckpointStoreFactory`
threads native IO/work ownership through capture, import and publication;
returned host IO is not proof of native retirement. Full selected-artifact
reuse, encrypted restart, paging composition and media-prefix qualification
remain open; see the [MiMo qualification scope](https://github.com/Layr-Labs/mlx-swift-lm/blob/3fd4944c3b3ee5cb45c5cbfac8805876332d3a29/docs/mimo-v26/qualification.md).

SSD activation and backend selection have separate exact-model defaults; see
the [backend and cache cohorts](../architecture/prefix-cache.md#kv-layouts).
Resident-memory retention defaults off. Runtime identity, disk/key and loaded
capability checks apply independently of family names. A paging fallback may
still use eligible complete recurrent or historical checkpoints on native
contiguous storage. Generic contiguous historical construction requires the
observed `completeCheckpointKVDTypes` input, not an inferred weight dtype.
Requested checkpoint compression can resolve to native without disabling the
eligible complete cache; the
[effective-profile rules](../architecture/kv-cache-quantization.md#native-execution-with-quantized-checkpoints)
cover persistent assistants and unsupported layouts.

All families also require a valid artifact prompt contract. The directory-based
check requires `chat_template.jinja` and a passing render self-check. The versioned
request-clock renderer supports `strftime_now` without changing the artifact
template. A supported family or backend alone does not grant
SSD eligibility (`provider-swift/Sources/ProviderCoreFoundation/PromptContractIdentity.swift`,
`compute(modelDirectory:)`).

Dense and MoE Qwen may use quantized model weights while keeping native-precision KV.
For complete checkpoints, an ordinary embedding must have `float16`, `bfloat16`
or `float32` weights. An affine `QuantizedEmbedding` instead binds activation
dtype to matching floating scales and biases; its packed integer weight dtype
is not used as KV or recurrent convolution-state dtype. Both declarations use
the same resolver. Other quantization modes, mismatched scale/bias dtypes or
unsupported types return no complete checkpoint capability
(`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35+CompleteCheckpoint.swift`,
`cbv2CheckpointActivationDType`, `cbv2CompleteCheckpointKVDTypes`;
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/Qwen35.swift`, `cbv2RecurrentStateSpec`).

Capability constants: `libs/mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/RecurrentStateV2.swift`
(`CBv2ModelCapabilities`); the per-family switch is in
`provider-swift/Sources/ProviderCore/Inference/Engine/Factory/EngineV2Factory+ModelAdapter.swift` (`ProductionModelAdapter`). Resolved paged execution requires the model's
paged capability. Selection, kill-switch effects and refusal or fallback depend
on live precision; see the
[backend and precision controls](../provider/cli-reference.md#providertoml-keys-read-by-the-cli).
When native recurrent targets use segmented paging, their per-layer native type
table is measured from the loaded target. Complete restoration supports both
native target storage layouts. For native live precision, model-scoped automatic
selection is defined by `EngineV2KVBackendPolicy.preferredBackend`; it does not
replace the loaded capability or checkpoint-identity gates.

## Status and outcome vocabularies

Closed enums in `provider-swift/Sources/ProviderCore/Protocol/Messages.swift`;
the coordinator's consumption is in
[../architecture/cache-aware-routing.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/cache-aware-routing.md).

| Enum | Values |
|---|---|
| `PrefixCacheStatusReason` | `ready`, `config_disabled`, `weight_hash_unavailable`, `runtime_identity_unavailable`, `unsupported_layout`, `unsupported_backend`, `paged_hybrid_unsupported`, `scan_pending`, `scan_failed`, `disk_unavailable`, `cache_init_failed` |
| `PrefixCacheDonationOutcome` | `donated`, `below_effective_token_floor`, `no_complete_block`, `lossy_snapshot`, `incomplete_layer_state`, `stage_size_exceeded`, `write_rate_limited`, `write_priority_limited`, `write_queue_full`, `already_durable`, `already_queued`, `cache_closed`, `disk_unavailable`, `write_failed`, `host_memory_unavailable`, `cache_epoch_changed`, `cache_maintenance_busy`, `disk_space_insufficient`, `unsafe_cache_root`, `write_io_failed`, `existing_cache_unreadable`, `cache_entry_evicted`, `skipped_novel` |

Store construction refusals use the closed enum
`SSDPrefixCacheConstructionFailure` (`SSDPrefixCacheFactory.swift`): `missing_weight_hash`,
`unsupported_plan`, `unsafe_path`, `key_unavailable`, `ephemeral_key_unavailable`,
`block_contract_mismatch`, `epoch_unavailable`, `prompt_contract_unavailable`,
`identity_unavailable`, `layout_unavailable`, `write_budget_unavailable`, plus
`cache_closed` for a built store closed with its slot. Both factories log them;
the attention-block factory also sends them as `prefix_construction_failure`
engine-health telemetry. Every store maps a refusal to the heartbeat status the
same way (`PrefixCacheConstructionStatus(refusal:)`,
`provider-swift/Sources/ProviderCore/Inference/PrefixCache/PrefixCacheEligibilityStatus.swift`):

| Refusal | `state` / `reason` |
|---|---|
| `unsafe_path` | `error` / `disk_unavailable` |
| `layout_unavailable`, `unsupported_plan` | `disabled` / `unsupported_layout` (or `paged_hybrid_unsupported`) |
| `missing_weight_hash` | `disabled` / `weight_hash_unavailable` |
| Every other refusal, and `cache_closed` | `error` / `cache_init_failed` |

An `error` status carries its cause as the optional heartbeat `detail`, which
local `/metrics`, `darkbloom status` and `darkbloom doctor` show too. An
attention-block store whose epoch was disowned at runtime reports
`epoch_unavailable`. A complete-checkpoint store whose startup `scanOnDisk`
fails (unsafe root, unreadable model root or fanout, or an invalid cache file
path) clears its index, refuses to advertise a capability and reports
`error` / `scan_failed` until a later load rescans
(`SSDHybridCheckpointStore+Maintenance.swift`, `markScanFailed`).

Sequence issuance under an epoch (`SSDCacheEpochStore.takeNextSequence`) keeps
a restarted or reopened record only with `1 <= nextSequence < UInt64.max` (the
same bounds are checked before owned retirement). A transient status/open/read
or write failure refuses that sequence but keeps the owned epoch so the next
receipt retries; a record that was read and is missing, unparseable, names
another schema/epoch/binding/sequence, or is observed as a non-regular or
oversized file refutes ownership and clears the epoch so the capability
withdraws. `PrefixCacheEvidenceSequencer` keeps v2 sequences increasing within
one epoch across a same-epoch capability change or transient capability
withdrawal, restarts at 1 only when the epoch changes, and revalidates the
capability after allocation before emitting a receipt. An SSD lookup hit with
no engine-measured stage time carries `0` and is floored to `>= 1.0` ms so the
receipt reaches the coordinator (`EngineV2RequestUsageSignal.swift`).

### Heartbeat advertisement coalescing (default off)

Registration always carries the full prefix-cache advertisement. With
`DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE` off (default), every heartbeat also
carries the full five-field advertisement exactly as before, byte for byte.
With the switch on, `PrefixCacheAdvertisementCoalescer` tracks the last
snapshot sent on the connection:

| Case | Heartbeat fields |
|---|---|
| First heartbeat on a connection, first heartbeat after registration, or a different snapshot (protocol version, models, memory models, statuses, donation outcomes) | All five `prefix_cache_*` fields are sent in full |
| Snapshot equals the last snapshot sent on this connection and less than `reannounceSeconds = 60` has elapsed | All five fields are omitted (heartbeat status, capacity and other fields are unchanged) |
| `reannounceSeconds` elapsed with no change | All five fields are sent again as a refresh |

A new connection resets the baseline so its first heartbeat is full. Rollback
is unset or `0`, restoring the parent full-snapshot heartbeat byte for byte.
Only the provider side is described here; the coordinator must treat the
omitted five-key set as unchanged from the connection's last snapshot, so keep
the switch off against coordinators that predate coalesced advertisements
(`PrefixCacheAdvertisementCoalescer.swift`, `CoordinatorClientState.swift`
`prefixCacheHeartbeatAdvertisement`, `CoordinatorClient+Registration.swift`
`buildHeartbeatFrame`).

A refusal is never cached: each model load builds its store again, so a cause
that clears (a remounted volume, freed disk space, an unlocked keychain) heals
at the next load. Nothing retries during a load, and a built engine never
attaches a store later.

`PrefixCacheDonationOutcome` has 23 known buckets.
Outcomes are cumulative process-local counters carrying no identifiers; each
donation call settles exactly one outcome
(`provider-swift/Sources/ProviderCore/KVCacheSSD/PrefixCacheDonationTelemetry.swift`).

`disk_space_insufficient` includes both failed free-space preflight and typed
`ENOSPC` errors during atomic file creation/rename. When maintenance removes
the donated endpoint before its receipt is published, the donation reports
`cache_entry_evicted`; the epoch is unchanged and no ready endpoint is
published (`SSDHybridCheckpointStore.performWrite`, `SSDNoFollowIO.posixError`).
`cache_epoch_changed` now occurs only across a whole-root rebuild, and
`cache_maintenance_busy` is reported only by providers older than the per-file
eviction change; both values stay in the vocabulary for them.

## Verification

`darkbloom cache status` checks saved storage settings and volume suitability;
it does not certify hardware firmware or prove a runtime cache hit. Runtime
observations remain available through these surfaces.

| Surface | What to look for | Code |
|---|---|---|
| Unified log subsystem `com.darkbloom.provider` (dev: `com.darkbloom.provider.dev`), category `prefix_cache` | Info-level `prefix cache stats (engine=v2, tier=ssd, model=…)` line every `DARKBLOOM_PREFIX_CACHE_STATS_INTERVAL_SECS` with cache kind, index/disk/staging counts and cumulative writes/drops; complete stores add I/O totals. `darkbloom logs` reads only the service subsystem `dev.darkbloom.provider` and does not show it; use `log show --info --last 1h --predicate 'subsystem == "com.darkbloom.provider" AND category == "prefix_cache"'` | `provider-swift/Sources/ProviderCore/KVCacheSSD/EngineV2Bridge+SSDPrefixCache.swift` (`startSSDPrefixCacheStatsLogger`), `provider-swift/Sources/ProviderBuildEnvironment/Identity.generated.swift` (`logSubsystem`, `serviceLogSubsystem`) |
| Same subsystem, category `ssd_prefix_cache` | One public warning per refused complete store: `complete prefix cache disabled for <model>: <failure> (<cause>)`, for example `key_unavailable` with the Secure Enclave/Keychain `OSStatus`. The cause is an error description, never key bytes or file contents. Attention-block stores log `ssd prefix cache disabled for <model>: …` | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDHybridCheckpointStoreFactory.swift` (`build`), `SSDPrefixCacheFactory.swift` (`make`) |
| `darkbloom status`, `darkbloom doctor` | `prefix_cache=ready`, `starting`, `off (<reason>)` or `FAILED (<reason>: <detail>)` on each slot line, with the cause and `→ fix:` under a failed one; `doctor` (and the desktop app's diagnostics) adds a `prefix cache` check. A load whose store failed also logs a fixed line for `darkbloom logs` and the model, cause and fix to `provider.log` | `provider-swift/Sources/ProviderCore/Diagnostics/PrefixCacheDiagnosis.swift`, `provider-swift/Sources/darkbloom/Diagnostics/KVBackendPosture.swift`, `provider-swift/Sources/ProviderCore/ProviderLoop+EngineV2.swift` (`reportPrefixCacheFailure`) |
| Local `/metrics` | `prefix_cache_status{model,state,reason}` mirrors the heartbeat status; an `error` status adds `detail="<construction failure>"`. `complete_prefix_key_persistent` is `1` only when the complete store's key is persistent. `darkbloom_ssd_write_budget_admissions_total{reason="admitted\|token_bucket_exhausted\|priority_limited\|ledger_cap_exhausted\|ledger_contended\|ledger_unavailable"}` counts provider-local write-budget admission outcomes with fixed labels only; no root, path, model or request identity | `provider-swift/Sources/ProviderCore/Server/LocalServingPosture.swift` (`LocalServingPostureRenderer`), `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDWriteBudget.swift` (`SSDWriteAdmissionMetrics`), `provider-swift/Sources/ProviderCore/Server/LocalMetricsResponder.swift` |
| Typed heartbeat | Optional `slots[].prefix_cache` observation with advancing age; cumulative units, freshness and bounded metrics are in [telemetry](../architecture/telemetry.md#durable-prefix-cache-observations) | `provider-swift/Sources/ProviderCore/KVCacheSSD/SSDPrefixCacheTelemetry.swift` (`SSDPrefixCacheTelemetryBox`) |
| Heartbeat → coordinator `GET /v1/cache/status` | `prefix_cache_statuses` per loaded model (`state`, `reason`, `backend`, `replay_strategy`, and `detail` behind an error) and aggregated donation outcomes | `Messages.swift` (`prefixCacheStatuses`), [coordinator/api/inference/exact_cache_status.go](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/coordinator/api/inference/exact_cache_status.go) (`HandleExactCacheStatus`) |
| `darkbloom benchmark --parity` | Loads the model on both KV backends and reports the prefix-reuse probe as PASS/FAIL/UNAVAILABLE | `provider-swift/Sources/darkbloom/BenchmarkCommand+Parity.swift` |

## Related

- [`../provider/cache-storage.md`](../provider/cache-storage.md) — set daily writes and select a disk

- [`../architecture/prefix-cache.md`](../architecture/prefix-cache.md) — layouts, reuse plan, construction gate
- [../architecture/cache-aware-routing.md](https://github.com/Layr-Labs/darkbloom-platform/blob/48a198c71a2d30feec5597bacf1101120f7f955d/docs/architecture/cache-aware-routing.md) — coordinator side
- [`../architecture/security/encryption.md`](../architecture/security/encryption.md) — key hierarchy
- [`../design/ssd-kv-cache.md`](../design/ssd-kv-cache.md), [`../design/ssd-kv-cache-v1-design.md`](../design/ssd-kv-cache-v1-design.md) — superseded design records
- Tests: `provider-swift/Tests/ProviderCoreTests/KVCacheSSD/SSDPrefixCacheTests.swift`

## Cluster cache ownership (experimental, staging)

`ClusterCacheIdentity` and `ClusterCacheWriterLease`
(`provider-swift/Sources/ProviderCore/KVCacheSSD/ClusterCacheOwnership.swift`,
mirrored on the coordinator side in `Layr-Labs/darkbloom-platform`) are the
ownership contracts clustering adds on top of the epoch seam, without
changing it: a cluster cache namespace is scoped to the authorization
boundary plus the exact model aggregate, prompt contract, build,
layout/shard placement, activation precision and cache epoch (fuzzy or
absent fields cannot construct an identity — safe miss by construction),
and writes are fenced to one authoritative owner per namespace and physical
root (canonical root keys, exact-owner admission, strict supersession, no
reconnect regain). No call site consumes them yet and there is no
cross-host raw-KV reuse contract; the epoch store, durable-budget
accounting and publication behavior are unchanged.

## Cluster prompt-prefix records

The two-Mac cluster's ranks keep their prompt prefixes in their own encrypted
records under `<cache base>/<encryptedCacheNamespace>/cluster-prefix-v1`
(`<cache base>/darkbloom/cluster-prefix-v1` in production; a dev build's pair
has its own namespace, as for `kv3`, so it never reads, evicts or sweeps
production's records; `ClusterPrefixCacheSettings.rootDirectoryName` in
`provider-swift/Sources/ProviderCore/Inference/Distributed/Installed/ClusterPrefixCacheSettings.swift`),
separate from the `kv3/` tier above and its DBK3 format
(`libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Prefix/QwenStagePrefixDiskTier.swift`,
`QwenStagePrefixDiskRecord.swift` beside it). Attention rows are stored at the
pair's checkpoint precision, `balanced` by default; the mechanism, eligibility
per family and bindings are in the
[cluster record encoding](../architecture/inference.md#cluster-ssd-prefix-record-encoding).

| Item | Value | Code |
|---|---|---|
| Path | `<root>/v1-<24 hex of the plan scope digest>/rank<r>/<32 hex keyed tag>.dbpx`; an encoding that encodes anything adds `\|records=<selection>:<profile identity>:<family>` to the plan scope, so its records live in their own directory | `QwenStagePrefixDiskTier.planDirectoryName`, `QwenStagePrefixDiskEncoding.planScopeSuffix` |
| File | Magic `DBPXSSD1`, the record's data key sealed with the owner-derived key, the JSON header sealed with the data key, then every unit sealed under a nonce made of its index | `QwenStagePrefixDiskIO` |
| Owner key | A random key of each Mac's `cluster worker-owner` process, held only in its memory and never written, in every serving mode. The Secure Enclave-rooted KEK is never opened or derived from. An owner serves one pair session, so its records last that session: the next rank that loads the plan deletes them, and the TTL removes the rest. Each rank seals only its own Mac's records, so the two Macs' keys differ and no key crosses the link. No key file is created or read; a key file an earlier build wrote is deleted | `DistributedInstalledPrefixSSD.ownerKey` |
| Attention units | Rows `[k * blockTokens, ...)` of every head of one entry; a frontier `f` on the block grid reads only its own units | `QwenStagePrefixDiskHeader.Attention` |
| Encoded entry | Header `nativeFrom` = committed tokens less the profile's `recentTokenCount` (128): per head, rows below it encoded (`encodedRowBytes`: codes, FP32 scales, FP32 offsets), the rest native; absent means every row native | `QwenStagePrefixDiskEncodedRows` |
| Record encoding | Header `encoding` (`quantization`, `identity`, `family`), absent for native records; must equal the tier's, and every entry's `nativeFrom` must be what that encoding writes, or the record is refused and deleted | `QwenStagePrefixDiskRestoreWork`, `QwenStagePrefixDiskTier` (`loadIndex`) |
| Always native | Recurrent and convolution state, speculative (MTP) history (a NextN history a record keeps as an attention entry included), GLM index keys and pool gates | `QwenStagePrefixDiskFamily`, `QwenStagePrefixDiskEncoding.nativeLayers` |
| History tokens | Header versions 3 (per frontier) and 4 (shared): a speculative history's `tokens` unit holds zeros of its size; a restore fills it with the prompt's tokens `[1, f)`, the prompt whose key matched. Pair records of versions 1/2, which held the IDs, are refused and removed when the plan that wrote them loads; builds before this change accept only 1 and 2 and treat 3 and 4 the same way. After an update, the old build's pair records sit in another plan directory: they are not reused, and they expire by TTL like other pair records, under the same conditions | `QwenStagePrefixDiskHeader.version`, `QwenStagePrefixDiskRestoreWork.fillHistoryTokens` |
| Restore | Decoded into page-aligned native buffers the arrays own: `[1, heads, frontier, width]` of the captured dtype, as a native record restores; older rows approximate | `QwenStagePrefixDiskRestoreWork.place` |
| Restored rows written again | An encoded row whose native bytes equal the decode of the same row in the record holding the prompt's deepest kept prefix on this rank is stored as that record's bytes, not encoded again (the codec is not idempotent on its own output); that record is pinned until the new one is written, and if it cannot be read the new record is dropped (`reason=verbatim_source_unreadable`). The `persist` line logs `verbatim_rows` | `QwenStagePrefixDiskVerbatimSource`, `QwenStagePrefixDiskTier.persist` |
| Switch | `DARKBLOOM_CLUSTER_PREFIX_SSD_QUANTIZATION` on the rank, from the owner ([configuration](configuration.md#cluster-ssd-prefix-record-precision)) | `QwenStagePrefixDiskEncoding.fromEnvironment` |
| Reuse expiry | After `ttlSeconds` (at most 1,800) from the last recorded use, or from the write under `DARKBLOOM_SSD_KV_TTL_MODE=fixed`, a rank stops offering that SSD record for new restores. A read already admitted may finish; during close it does not refresh the timestamp. A separate resident copy has its own admission rules. A later capture can replace an expired record on the writer queue if unpinned and admitted within the write limits; a busy pin causes a counted drop. | `QwenStagePrefixDiskTier` (`expired`, `restore`, `persist`) |
| File cleanup | The rank schedules passes at a 60-second interval and checks its records at writes and load. A running provider also checks idle plans under the currently selected, accessible product cache root. It holds the plan's exclusive `in-use` lease, reads only `expiry-ttl` for the rank's last applied duration, and uses the shorter of that and the local TTL (local alone for older unstamped ranks). It skips unreadable settings, mismatched volumes, held plans and a stamp it cannot open; an empty or malformed stamp (an interrupted write) counts as none, so the local TTL applies. A plan whose `in-use` file is missing (an earlier version's interrupted removal, or a crash between creating a plan and its lock) gets a new one, but only while no rank holds the cache root: every rank holds the root shared from before it creates a plan, and the pass, unpair and switch-off take it exclusively for this. A failed unlink on the rank keeps the record unoffered and due, so its next pass retries it. Due files are eligible for removal; pins, shutdown, inaccessible storage or I/O delays can postpone cleanup. A pass on restart or model load can remove files still due. | `QwenStagePrefixDiskTier.runExpiryPass`, `ClusterPrefixRecordExpiry`, `ClusterPrefixRecordDirectory.cleanupTTL` |
| Cleanup limits | Removal is best effort; a TTL bounds reuse, not when a file is removed. A running rank deletes through its opened rank directory, while its restores, final renames, staging and load use paths: a replaced cache directory or volume can make them fail (no reuse), and that rank does not clean it. Two processes of one rank are not excluded from each other; a record the earlier one finishes after the later one loaded is removed after the later one closes. Close waits a bounded time; an operation already admitted keeps the plan lease until it ends. An interrupted removal of an empty plan can leave an empty `.retiring-…` directory until a later unpair. On the Mac that ends the pair, a plan still in use at unpair is not retried; its files follow TTL cleanup. While an earlier unpair's cleanup waits for its original cache selection, a later unpair on that Mac does not remove the current selection's pair cache; those files follow ordinary TTL cleanup | `QwenStagePrefixDiskTier`, `ClusterPrefixPlanReclaim`, `ClusterMemberCacheControl.Store`, `ClusterUnpairing` |
| Record frontiers | The deepest captured frontier's attention rows once, and the recurrent state at it and at each captured frontier on the record grid: `strideTokens` (2,048) rounded up to the block and doubled until at most `maximumGridFrontiers = 8` remain | `QwenStagePrefixDiskTier.persist` |
| Write-behind bound | At most `maximumQueuedJobs = 2` records queued and `QwenStagePrefixDiskPolicy.queuedBytesBound` host bytes (a sixty-fourth of memory, at least 256 MiB); a persist beyond either is dropped (`event=persist-dropped reason=queue_full` or `queue_bytes`) and serving never waits. A Qwen3.8 27B tensor-parallel rank's record holds 32,768 bytes a prompt token and 76,972,032 bytes a recurrent state, so a deepest frontier from about 114,688 tokens (256 GB), 49,664 (128 GB) or 20,992 (64 GB) on is not written | `QwenStagePrefixDiskConfiguration.maximumQueuedBytes`, `QwenStagePrefixDiskPolicy.queuedBytesBound` |
| Qwen tensor-parallel scope | The plan scope binds the plan and shares, artifact, storage, both builds, the assistant policy and the prefix policy (`QwenTensorParallelBatchPrefixBudget.policy`); records of another policy live in another directory and are never offered | `QwenTensorParallelPrefixDisk.planScope` |

## GLM cluster image exclusion

| Input | SSD prefix behavior | Enforcement |
|---|---|---|
| Bounded GLM cluster still image | No restore or capture; cold prompt on both ranks | `agreeGLM5NextStagePrefixPlan` in `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/GLM5Next/Prefix/GLM5NextStagePrefix.swift` |

See [image prefix isolation](../architecture/prefix-cache.md#glm-cluster-image-prefix-isolation).

## Cluster prefix tenant partitions

Each pair rank's SSD records carry the request's partition in their sealed
record scope; directories, file names (keyed tags of the record key) and the
record format are unchanged.

| Request (`ClusterWorkerReservation.prefixCache`) | SSD record behavior | Enforcement |
|---|---|---|
| None (cache on, no salt) | The plan's earlier scope; read and written as before | `ClusterWorkerPrefixCache.scope` in `libs/darkbloom-cluster/Sources/DarkbloomClusterProtocol/ClusterWorkerPrefixCache.swift` |
| `tenant` | Scope carries `\|tenant=` and the salt's SHA-256 digest; offered, restored and written only for that tenant | the same helper, through `qwenStagePrefixScope`, `QwenTensorParallelResidentRuntime.batchPrefixScope`, `GLM5NextTensorParallelResidentRuntime.prefixDiskScope` and `Gemma4TensorParallelPrefix.scopes` |
| `disabled` | Nothing offered, restored or written | the same helper (no scope) |

See [cluster prefix tenant partitions](../architecture/prefix-cache.md#cluster-prefix-tenant-partitions).

## Cluster resident sliding restore

| Operation | SSD effect | Implementation |
|---|---|---|
| Bounded chronological restoration of a cluster sliding prefix | None; resident request rows only, no DBK3 format or persistent identity change | `CBv2PagedPrefixRestore.write` in `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/State/CBv2PagedPrefixRestore.swift` |

See [cluster sliding prefix adoption](../architecture/prefix-cache.md#cluster-sliding-prefix-adoption).

## Nemotron prefix frontier compatibility

Registered Nemotron SSD prefix reuse accepts only original global prefill
chunk boundaries. The `nemotron-prefix-chunk-grid-v1` numerical receipt changes
its cache scope, so records created under the former final-token split are not
offered in that scope. Authentication, rank ownership, storage limits, restore
confirmation and retirement remain unchanged. See the
[chunk-grid reuse policy](../architecture/prefix-cache.md#nemotron-chunk-grid-reuse).

## Gemma prefix frontier compatibility

Gemma 4's `gemma4-original-chunk-grid-v1` numerical receipt separates the
registered rows' new existing-chunk prefix scope from prior final-token-split
records. Resident and SSD hits obey identical frontier filtering and bilateral
restore confirmation. See [Gemma reuse](../architecture/prefix-cache.md#gemma-chunk-grid-reuse).

MiMo cluster independent page histories are not eligible for the contiguous
trained-head COMPLETE checkpoint codec. Plain, compact, MTP and phase page
paths disable cluster prefix reuse; the standalone contiguous row above keeps
its existing contract. See [the cluster boundary](../architecture/prefix-cache.md#mimo-cluster-paged-mode-boundary)
and `MiMoV26MTPHistoryStorage` in
`libs/mlx-swift-lm/Libraries/MLXLLM/Models/MiMo/MiMoV26MTP.swift`.

The Qwen27 TP batch prefix cache is resident memory only. It does not read,
write or reinterpret an encrypted SSD checkpoint. Its keys, bounded storage
and bilateral lifetime are described in the [prefix architecture](../architecture/prefix-cache.md#cluster-sliding-prefix-adoption).

## Muse Glimmer activation

Recognized Muse Glimmer 30B model IDs participate in default SSD activation. The existing cache identity, capability and request policy checks still apply. A local catalog listing grants no permission to reuse another model’s checkpoints.
