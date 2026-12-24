// Copyright © 2026 Eigen Labs.
//
// Env gates, budgets, and thresholds for the encrypted SSD KV-offload
// prefix cache (the v0.7.5 tier that replaces resident-RAM caching:
// donated KV is written to disk encrypted, RAM stays with live serving,
// matching prefixes are loaded back instead of recomputed).
//
// Environment parsers and thresholds use explicit inputs with production
// defaults. The daily write cap resolves the invocation's saved setting before
// its environment fallback. The production gate lives in `PrefixCachePolicy`;
// this file owns SSD-specific knobs.
//
// Threat model: T-041 (the SSD tier reintroduces an at-rest artifact —
// leak #2 is closed by HMAC-keyed names, `SSDLookupKeys`; the 30-minute
// sliding TTL below bounds the at-rest window and the cross-restart
// TTFT-oracle window). SEC-035 stays the accepted residual.

import Foundation

enum SSDPrefixCachePolicy {

    /// Explicit experiment: encoded length is content-dependent even though
    /// plaintext and byte-plane width remain inside authenticated encryption.
    static let compressionEnvironmentFlag = "DARKBLOOM_PREFIX_CACHE_SSD_COMPRESSION"

    static func losslessCompressionEnabled(modelId: String, environment: [String: String]) -> Bool {
        !modelId.lowercased().contains("mimo")
            && ["1", "lz4"].contains(environment[compressionEnvironmentFlag]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "lz4")
    }

    // MARK: - TTL

    /// Sliding TTL override (seconds): **30 minutes MAXIMUM**, sliding on
    /// hit. The original ship decision (Gaj, 2026-07-07) was 15 minutes,
    /// set while every capacity eviction also rotated the cache epoch.
    /// Eviction no longer rotates (2026-09-26, prefix-cache hit-rate
    /// analysis), so the TTL is what bounds reuse; it is raised to 30
    /// minutes, which still outlasts the coordinator's 10-minute holder TTL
    /// and bounds both the at-rest window and the cross-restart TTFT-oracle
    /// window (T-041). Default and maximum stay equal, so the env var can
    /// only SHORTEN the TTL; values ≤ 0, above the maximum, or malformed
    /// fall back to the 30-minute default. Any longer TTL needs a fresh
    /// SEC-035 sign-off.
    static let ttlEnvironmentFlag = "DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS"
    static let maxTTLSeconds: Int64 = 1_800
    static let defaultTTLSeconds: Int64 = 1_800

    static func ttlSeconds(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int64 {
        guard let raw = environment[ttlEnvironmentFlag],
            let n = Int64(raw.trimmingCharacters(in: .whitespaces)), n > 0, n <= maxTTLSeconds
        else { return defaultTTLSeconds }
        return n
    }

    /// Whether a hit extends an entry's reuse. `sliding` (the default)
    /// restarts its TTL at each hit; `fixed` never does, so an entry is not
    /// reused `ttlSeconds` after it was written; maintenance removes its file
    /// later. `DARKBLOOM_SSD_KV_TTL_MODE` selects it; unset or empty is
    /// `sliding`, and any value but `sliding` is `fixed`, the shorter reuse.
    enum TTLMode: String, Sendable, Equatable {
        case sliding, fixed
        var refreshesOnHit: Bool { self == .sliding }
    }

    static let ttlModeEnvironmentFlag = "DARKBLOOM_SSD_KV_TTL_MODE"

    static func ttlMode(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TTLMode {
        guard let raw = environment[ttlModeEnvironmentFlag]?.trimmingCharacters(in: .whitespaces).lowercased(),
            !raw.isEmpty
        else { return .sliding }
        return raw == TTLMode.sliding.rawValue ? .sliding : .fixed
    }

    // MARK: - Speculative first-sight writes

    /// Speculative first-sight checkpoints' own daily share: one TTL's worth
    /// of the daily cap (2.08% at the 30-minute TTL), in a separate ledger.
    /// They still count in the shared budget but never spend its last share,
    /// and pause for a day after a proven or novel write finds the total
    /// budget exhausted (`SSDWriteRateLimiter.consumeSpeculative`).
    static func speculativeHeadroomFraction(ttlSeconds: Int64) -> Double {
        Double(min(max(0, ttlSeconds), maxTTLSeconds)) / 86_400
    }

    // MARK: - Endurance (daily write cap)

    /// Root-wide rolling-day budget for SSD write endurance. `0` ⇒ unlimited;
    /// malformed/negative ⇒ the default.
    static let writeCapEnvironmentFlag = "DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY"

    /// The default where every checkpoint is written at once: a lower one costs
    /// hits there (calculated from live files: 250 GB keeps 56% of Gemma's).
    static let writeThroughBytesPerDay = 4_000 * 1_000_000_000

    /// The most the default allows while new checkpoints wait in memory
    /// (`SSDHeldFiles.isActive`), and with the same switch on Macs too small for
    /// that, whatever the disk. A quarter of it can go at once, so no 24 hours
    /// see more than 300 GB, all models together.
    static let maximumDefaultWriteBytesPerDay = 240 * 1_000_000_000
    /// For a volume that does not tell its size.
    static let unknownDiskWriteBytesPerDay = maximumDefaultWriteBytesPerDay

    /// A quarter of the disk's capacity a day, at most 240 GB. Consumer drives
    /// are commonly rated for 600 TB written per TB of capacity, so a cache that
    /// used it up every day would take over 6.5 years, whatever its admission
    /// rules do. A saved or environment value replaces it.
    static func defaultMaxWriteBytesPerDay(diskCapacityBytes: Int?) -> Int {
        guard let capacity = diskCapacityBytes, capacity > 0 else { return unknownDiskWriteBytesPerDay }
        return min(maximumDefaultWriteBytesPerDay, capacity / 4)
    }

    static func maxWriteBytesPerDay(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        CacheStorage.dailyWriteBytes(settings: CacheStorage.settings, environment: environment)
    }

    /// Opt-in: share one in-process write-budget token bucket across every SSD
    /// cache store writing to the same root (up to three model slots per
    /// provider). While new checkpoints can wait in memory they always share.
    static let sharedWriteBudgetFlag = "DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET"

    static func sharedWriteBudget(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isOptedIn(sharedWriteBudgetFlag, environment: environment)
    }

    /// Who may write when the budget is scarce, while new checkpoints can wait
    /// in memory. Default ON (`0`/`false`/`no`/`off` disables): the order of
    /// `SSDWritePriority`, and at most `writeBurstFraction` of a day at once, so
    /// the budget lasts the day. Off, everything new may spend 90% of it, and a
    /// whole day's budget at once.
    static let writeOrderFlag = "DARKBLOOM_PREFIX_CACHE_SSD_WRITE_ORDER"
    static let writeBurstFraction = 0.25

    static func writeOrder(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        !isOptedOut(writeOrderFlag, environment: environment)
    }

    static func burstFraction(environment: [String: String]) -> Double {
        writeOrder(environment: environment) ? writeBurstFraction : 1
    }

    /// Default ON (`0`/`false`/`no`/`off` disables): complete-checkpoint prefix
    /// digests stream the token bytes into HMAC-SHA256 in bounded batches, and
    /// an MTP `assistantTokens` tensor segment is built directly for its
    /// requested byte range. Both produce the same bytes as the parent paths;
    /// off restores the parent code.
    static let fastCheckpointCodecFlag = "DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC"

    static func fastCheckpointCodec(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !isOptedOut(fastCheckpointCodecFlag, environment: environment)
    }

    /// Default OFF: when on, complete-checkpoint advisory admission reserves
    /// the serialized on-disk size the writer charges (header, framing and
    /// authentication tags included) instead of the smaller plaintext payload
    /// size. Off keeps the parent plaintext-byte admission.
    static let exactBudgetAdmissionFlag = "DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION"

    static func exactBudgetAdmission(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isOptedIn(exactBudgetAdmissionFlag, environment: environment)
    }

    /// Default OFF: when on, complete-checkpoint `publishReady` announces the
    /// full currently fresh durable anchor set for the prompt chain (bounded
    /// to 16) instead of only the boundaries this request just wrote. Off
    /// keeps the parent `positions`-driven behavior.
    static let readyFullAnchorsFlag = "DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS"

    static func readyFullAnchors(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isOptedIn(readyFullAnchorsFlag, environment: environment)
    }

    /// Default OFF: when on, an SSD lookup hit that reaches the provider
    /// without an engine-measured stage time stamps `0.0` ms so the sequencer
    /// emits it at its conservative `>= 1.0` ms floor and refreshes the
    /// coordinator holder. Off keeps the parent behavior (unmeasured SSD
    /// checkpoint hits are dropped by the sequencer).
    static let ssdHitStageFloorFlag = "DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR"

    static func ssdHitStageFloor(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isOptedIn(ssdHitStageFloorFlag, environment: environment)
    }

    /// The operator's value; nil when unset or malformed.
    static func environmentMaxWriteBytesPerDay(environment: [String: String]) -> Int? {
        guard let raw = environment[writeCapEnvironmentFlag],
            let gb = Double(raw.trimmingCharacters(in: .whitespaces)),
            gb >= 0, gb.isFinite, gb < Double(Int.max) / 1_000_000_000
        else { return nil }
        return Int(gb * 1_000_000_000)  // 0 ⇒ unlimited
    }

    // MARK: - Adoption benefit gate

    /// Minimum effective tokens (matched − recompute bound) for staging to
    /// pay off — below this the stage I/O costs more than the recompute it
    /// saves on a fast box (spec §7: 1,024 is the first
    /// net-positive-everywhere size).
    static let minEffectiveTokensFlag = "DARKBLOOM_PREFIX_CACHE_SSD_MIN_EFFECTIVE_TOKENS"
    static let defaultMinEffectiveTokens = 1024

    static func minEffectiveTokens(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        guard let raw = environment[minEffectiveTokensFlag],
            let n = Int(raw.trimmingCharacters(in: .whitespaces)), n > 0
        else { return defaultMinEffectiveTokens }
        return n
    }

    // MARK: - Windowed sidecar (WS-4.2)

    /// Persist and restore the sliding window alongside the full-attention
    /// blocks. **Default OFF.** WS-4.2 lands the format, the write/read paths
    /// and staging plumbing. Reducing the donation floor would additionally
    /// require an engine row that can install the restored window. Until that
    /// consumer exists this knob exercises the sidecar format without changing
    /// the conservative replay bound or donation floor.
    ///
    /// Costs it turns on, measured against gemma-4's real geometry (25
    /// sliding layers × 8 KV heads × 256 head dim vs 5 full layers × 2 × 512,
    /// i.e. 204,800 vs 20,480 fp16 bytes per token — a 10:1 ratio):
    /// +52.4 MB of disk per newly covered 256-token block and +209.7 MB on
    /// the terminal-four stage read.
    static let windowSidecarFlag = "DARKBLOOM_PREFIX_CACHE_SSD_WINDOW_SIDECAR"

    static func windowSidecarEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let raw = environment[windowSidecarFlag]?
            .trimmingCharacters(in: .whitespaces).lowercased()
        return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
    }

    /// Per-adoption staged-bytes cap (bounds the transient staging RAM and
    /// the pre-submit read).
    static let maxStageMBFlag = "DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MB"
    static let defaultMaxStageBytes = 1024 * 1_048_576  // 1 GiB

    static func maxStageBytes(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        configuredMaxStageBytes(environment: environment) ?? defaultMaxStageBytes
    }

    static let checkpointMaxStageMBFlag = "DARKBLOOM_PREFIX_CACHE_SSD_CHECKPOINT_MAX_STAGE_MB"

    private static func configuredMaxStageBytes(
        environment: [String: String], flag: String = maxStageMBFlag
    ) -> Int? {
        guard let raw = environment[flag],
            let mb = Int(raw.trimmingCharacters(in: .whitespaces)), mb > 0,
            mb < Int.max / 1_048_576
        else { return nil }
        return mb * 1_048_576
    }

    /// Skip adoption when the ESTIMATED stage time (at the conservative
    /// pipeline rate below) exceeds this — TTFT-deadline interplay
    /// (spec §6/§7): staging happens before `engine.submit`, so it must
    /// never eat a meaningful slice of the coordinator dispatch deadline.
    static let maxStageMillisFlag = "DARKBLOOM_PREFIX_CACHE_SSD_MAX_STAGE_MS"
    static let defaultMaxStageMillis = 1000

    static func maxStageMillis(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        configuredMaxStageMillis(environment: environment) ?? defaultMaxStageMillis
    }

    private static func configuredMaxStageMillis(environment: [String: String]) -> Int? {
        guard let raw = environment[maxStageMillisFlag],
            let ms = Int(raw.trimmingCharacters(in: .whitespaces)), ms > 0
        else { return nil }
        return ms
    }

    /// A complete checkpoint restores a whole prompt prefix from one file, so
    /// the byte cap is a token cap: on the 4,096-token prefill grid, Qwen 3.8
    /// with MTP restores at most 8,192 tokens at 1 GiB and about 94,000 at
    /// 7 GiB. Deeper captures and restores hold larger transient ledger
    /// reservations, so only large-memory Macs default to the deeper cap;
    /// explicit settings still win. A full-size file estimates about 5 s at
    /// the conservative 1.5 GB/s rate, so the byte cap, not the 15 s time
    /// cap, binds. Attention block caches keep the general defaults.
    static let largeMemoryThresholdBytes: UInt64 = 48 << 30
    static let largeMemoryCompleteCheckpointStageBytes = 7168 * 1_048_576  // 7 GiB
    /// Macs at this size can admit a 400K Qwen4-35B-A3B checkpoint with its
    /// MTP history (about 15 GiB packed, ~40 KB per token) beside the slot's
    /// weights and KV grant. A 16 GiB file still estimates about 11.5 s at
    /// the conservative rate, under the same 15 s cap. A restore reserves its
    /// destination bytes on the shared ledger and stays cold if they do not fit.
    static let elevatedMemoryThresholdBytes: UInt64 = 128 << 30
    static let elevatedStageFlag = "DARKBLOOM_PREFIX_CACHE_SSD_ELEVATED_STAGE"
    static let elevatedMemoryCompleteCheckpointStageBytes = 16 * 1_073_741_824  // 16 GiB
    static let largeMemoryCompleteCheckpointStageMillis = 15_000

    static func completeCheckpointMaxStageBytes(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        if let configured = configuredMaxStageBytes(environment: environment, flag: checkpointMaxStageMBFlag)
            ?? configuredMaxStageBytes(environment: environment)
        {
            return configured
        }
        if physicalMemoryBytes >= elevatedMemoryThresholdBytes, environment[elevatedStageFlag] == "1" {
            return elevatedMemoryCompleteCheckpointStageBytes
        }
        if physicalMemoryBytes >= 256 << 30 { return 12 << 30 }
        return physicalMemoryBytes >= largeMemoryThresholdBytes
            ? largeMemoryCompleteCheckpointStageBytes : defaultMaxStageBytes
    }

    static func completeCheckpointMaxStageMillis(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        configuredMaxStageMillis(environment: environment)
            ?? (physicalMemoryBytes >= largeMemoryThresholdBytes
                ? largeMemoryCompleteCheckpointStageMillis : defaultMaxStageMillis)
    }

    /// Conservative end-to-end read+decrypt planning rate (read and decrypt
    /// serialized on one core; typical overlapped rate is ~2×).
    static let conservativeStageBytesPerSecond: Double = 1_500_000_000

    /// Estimated stage time for `bytes` at the conservative rate.
    static func estimatedStageMillis(bytes: Int) -> Int {
        Int(estimatedStageMillisDouble(bytes: bytes))
    }

    /// Wire/scoring estimate for a future read of the durable leading run.
    /// Positive durable bytes always carry a positive cost, and hostile sizes
    /// are bounded to the protocol's ten-minute ceiling.
    static func estimatedStageMillisDouble(bytes: Int) -> Double {
        guard bytes > 0 else { return 0 }
        let estimate = (Double(bytes) / conservativeStageBytesPerSecond) * 1000.0
        guard estimate.isFinite else { return PrefixCacheReadyResult.maxStageMs }
        return min(PrefixCacheReadyResult.maxStageMs, max(1, estimate.rounded(.up)))
    }

    // MARK: - Measured retention experiment

    static let utilityRetentionFlag = "DARKBLOOM_PREFIX_CACHE_SSD_UTILITY_RETENTION"

    /// MiMo always keeps its existing policy.
    static func utilityRetentionEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment, modelId: String
    ) -> Bool {
        guard !modelId.lowercased().contains("mimo") else { return false }
        let value = environment[utilityRetentionFlag]?.trimmingCharacters(in: .whitespaces).lowercased()
        return ["1", "true", "yes", "on"].contains(value ?? "1")
    }

    // MARK: - Covered writes

    /// Default ON for Gemma 4 26B (`0`/`false`/`no`/`off` disables): a prefix
    /// other prompts repeat admits the checkpoints inside it, not the deeper
    /// ones of the same prompt. A Gemma file is mostly its sliding windows,
    /// about 115 MB at any depth, and nearly every long prompt wrote one at
    /// its own end that no later prompt restored. Conversations
    /// (`FollowUpCheckpointAdmission`) and local repeats still write theirs,
    /// and so does a prompt deeper than `coveredWritesMaxPosition`.
    static let coveredWritesFlag = "DARKBLOOM_PREFIX_CACHE_SSD_COVERED_WRITES"
    static let coveredWritesModelIDs: Set<String> = ["gemma-4-26b-qat-4bit", "gemma-4-26b-8bit"]

    /// Deeper checkpoints are written on any fleet repeat, as without the
    /// switch: a chat's first prompt looks like a one-shot job, and the longer
    /// it is the more its second turn has to read again.
    static let coveredWritesMaxPosition = 4_096

    static func coveredWritesOnly(
        environment: [String: String] = ProcessInfo.processInfo.environment, modelId: String
    ) -> Bool {
        coveredWritesModelIDs.contains(modelId) && !isOptedOut(coveredWritesFlag, environment: environment)
    }

    // MARK: - Low-disk guard

    /// Writes stop below a fixed 20 GiB free-space reserve. The reserve does
    /// not grow with the physical disk: large volumes with ample free bytes
    /// must not lose caching solely because their free percentage is small.
    /// Reads are unaffected.
    static let lowDiskAbsoluteFloorBytes = 20 * 1_073_741_824

    static func lowDiskFloorBytes(volumeCapacityBytes _: Int) -> Int {
        lowDiskAbsoluteFloorBytes
    }

    /// Cooldown after an ENOSPC mid-write before writes are retried.
    static let enospcCooldownSeconds: Int64 = 600

    // MARK: - Durability

    /// Per-file F_FULLFSYNC is OFF by default for the SSD tier (deviation
    /// from the legacy store, spec §4.5): a best-effort cache doesn't need
    /// power-loss durability — GCM auth catches torn/lost writes and the
    /// reader deletes bad files — and skipping the flush saves ~2–15 ms
    /// per block write plus real flash wear.
    static let strictFsyncFlag = "DARKBLOOM_PREFIX_CACHE_SSD_STRICT_FSYNC"
    /// Delta checkpoints (`SSDCheckpointDeltaLayout`); a negative value disables them.
    static let incrementalCheckpointsFlag = "DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS"

    static func incrementalCheckpoints(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        !isOptedOut(incrementalCheckpointsFlag, environment: environment)
    }

    /// `1`/`true`/`yes`/`on`, the default on M5 Ultra
    /// (`SDKFeatureDefaults.m5UltraOnly`): restores join a compressed chunk's
    /// byte planes by the element instead of by the byte. Same bytes, same checks.
    static let fastPlanesFlag = "DARKBLOOM_PREFIX_CACHE_SSD_FAST_PLANES"

    static func fastPlanes(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        isOptedIn(fastPlanesFlag, environment: environment)
    }

    /// Complete-checkpoint restores read and authenticate chunks ahead of the
    /// copy into staged memory (`SSDChunkPrefetcher`); a negative value keeps
    /// the sequential stage.
    static let parallelStageFlag = "DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE"

    static func parallelStage(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        !isOptedOut(parallelStageFlag, environment: environment)
    }

    /// Opt-in. A later un-staged duplicate donation of a durable complete
    /// checkpoint reuses the metadata-only identity proof recorded by a
    /// previous full validation of the unchanged file; off (the default)
    /// reauthenticates every duplicate.
    static let duplicateIdentityCacheFlag = "DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE"

    static func duplicateIdentityCache(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isOptedIn(duplicateIdentityCacheFlag, environment: environment)
    }

    /// Deliver a non-native-tracked donor's response before its complete
    /// checkpoint is durable (default on; `0`/`false`/`no`/`off` disables). Rows,
    /// the service allowance and the KV reservation are still held until the
    /// write finishes; only the client stops waiting.
    static let terminalBeforePublicationFlag = "DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION"

    static func terminalBeforePublication(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !isOptedOut(terminalBeforePublicationFlag, environment: environment)
    }

    /// Terminal generated-token complete checkpoints, shared with the SDK's
    /// `CBv2TerminalGeneratedCheckpoint` (default off). `1`, `true`, `yes` or
    /// `on` (trimmed, any case) enable; unset, empty or anything else is off.
    /// When off, the provider write path and ready evidence stay unchanged.
    static let terminalGeneratedCheckpointFlag = "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED"

    static func terminalGeneratedCheckpoint(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard
            let value = environment[terminalGeneratedCheckpointFlag]?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !value.isEmpty
        else { return false }
        return ["1", "true", "yes", "on"].contains(value)
    }

    static func strictFsync(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isOptedIn(strictFsyncFlag, environment: environment)
    }

    /// Default ON (`=0` disables): the startup SSD recovery scan enumerates fanouts and reads
    /// DBK3 headers through pinned descriptor-relative no-follow handles
    /// instead of re-walking the absolute path per entry. Off keeps the parent
    /// Foundation scan path untouched.
    static let pinnedRecoveryScanFlag = "DARKBLOOM_PREFIX_CACHE_SSD_PINNED_RECOVERY_SCAN"

    static func pinnedRecoveryScan(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !isOptedOut(pinnedRecoveryScanFlag, environment: environment)
    }

    /// An off-by-default flag is on only for 1, true, yes or on, in any case
    /// and with surrounding spaces or tabs.
    private static func isOptedIn(_ flag: String, environment: [String: String]) -> Bool {
        let value = environment[flag]?.trimmingCharacters(in: .whitespaces).lowercased()
        return ["1", "true", "yes", "on"].contains(value)
    }

    /// An on-by-default flag is off only for 0, false, no or off, in any case
    /// and with surrounding spaces or tabs.
    private static func isOptedOut(_ flag: String, environment: [String: String]) -> Bool {
        let value = environment[flag]?.trimmingCharacters(in: .whitespaces).lowercased()
        return ["0", "false", "no", "off"].contains(value)
    }

    // MARK: - Write-behind bounds

    /// Max donation jobs buffered behind the serial write-behind consumer
    /// (the CheckpointCapturePipeline in-flight cap pattern). Overflow
    /// DROPS the donation — the engine is never back-pressured. The
    /// complete-checkpoint store applies the same bound to its unsettled
    /// jobs, the one being written included. The count is not the memory
    /// bound: attention jobs must also fit the queued-byte cap below, and a
    /// queued complete checkpoint holds only donor state and I/O scratch
    /// that stay charged to the admission or process memory ledger. The
    /// engine releases a complete-checkpoint donor's state only after all its
    /// checkpoints settle, and ends its stream then too unless its terminal
    /// precedes publication (`terminalBeforePublication`), so under write
    /// backlog a deeper queue trades longer-held donor memory, and stream-end
    /// latency where the terminal waits, for fewer dropped checkpoints.
    static let writeQueueMaxJobs = 6
    /// Unsettled speculative first-sight jobs on their own writer lane, the
    /// one being written included. A queued job holds its donor's checkpoint
    /// state, so the lane stays shallow; overflow is refused as
    /// `skipped_novel`.
    static let speculativeWriteQueueMaxJobs = 2
    /// Floor on host bytes queued across buffered donation jobs. The
    /// effective cap is `max(this, maxStageBytes + writeQueueSlackBytes)`
    /// (SSDPrefixCache init) so ONE full max-size donation — a ~600 MB
    /// gemma-4 long-context tail under the per-donation gate — always
    /// fits; a second concurrent large donation is dropped with a counter
    /// (deliberate: bounded transient RAM, never a silent stall).
    static let writeQueueMaxBytes = 512 * 1_048_576
    /// Headroom above `maxStageBytes` in the effective queue-byte cap.
    static let writeQueueSlackBytes = 256 * 1_048_576
}
