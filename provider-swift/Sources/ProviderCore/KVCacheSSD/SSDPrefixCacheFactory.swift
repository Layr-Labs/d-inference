// Copyright © 2026 Eigen Labs.
//
// Production construction of the default SSD prefix cache for a CBv2-supported
// model slot: Secure-Enclave-rooted KEK (the reviewed legacy key hierarchy,
// unchanged), a per-model directory under `darkbloom/kv3`, saved settings and
// environment fallback, startup scan, and periodic TTL sweep. Donation is benefit-gated.
//
// Returns nil — tier disabled, slot serves uncached — when the KEK is
// unavailable (unsigned build without the keychain entitlement), unless
// `DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL=1` (test/stress only: a
// process-random in-memory KEK; files intentionally do NOT survive
// restart, and the HMAC names derived from it are unfindable next run —
// the startup scan's binding checks then delete them).

import CryptoKit
import Foundation
import MLXLMCommon
#if canImport(os)
import os
#endif

/// Typed SSD store construction refusal. Telemetry, the local `/metrics`
/// `prefix_cache_status` `detail` label and the heartbeat status's optional
/// `detail` carry the raw value behind an error; the status `reason` keeps the
/// coordinator's closed `PrefixCacheStatusReason` vocabulary.
public enum SSDPrefixCacheConstructionFailure: String, Codable, Sendable, CaseIterable {
    case missingWeightHash = "missing_weight_hash"
    case unsupportedPlan = "unsupported_plan"
    case unsafePath = "unsafe_path"
    case keyUnavailable = "key_unavailable"
    case ephemeralKeyUnavailable = "ephemeral_key_unavailable"
    case blockContractMismatch = "block_contract_mismatch"
    case epochUnavailable = "epoch_unavailable"
    case promptContractUnavailable = "prompt_contract_unavailable"
    case identityUnavailable = "identity_unavailable"
    case layoutUnavailable = "layout_unavailable"
    case writeBudgetUnavailable = "write_budget_unavailable"
    /// Not a refusal: a built store was closed with its slot (unload,
    /// retirement or engine recovery) while the slot was still reported.
    case cacheClosed = "cache_closed"
}

enum SSDPrefixCacheFactory {

    #if canImport(os)
    private static let logger = Logger(
        subsystem: BuildEnvironment.current.logSubsystem, category: "ssd_prefix_cache")
    #endif

    /// The SSD tier's OWN root: `<cacheDirectory>/<encryptedCacheNamespace>/kv3/<modelKey>`
    /// (`CacheStorage.root`, one namespace per build environment) with `modelKey = SHA256(modelId)[:12]` — stable across weight
    /// re-downloads (the metadata weightHash binding invalidates stale
    /// files).
    ///
    /// DELIBERATELY OUTSIDE the retired pre-v0.7.5 `darkbloom/kv` root, so
    /// this tier never shares a directory with that tier's leftovers.
    static let ssdRootDirectoryName = CacheStorage.rootDirectoryName
    /// Testbed-only ephemeral KEK opt-in.
    static let allowEphemeralEnvironmentKey = PrefixCacheTestEnvironment.allowEphemeralKey
    /// Testbed-only isolated root. Requires the explicit test opt-in; ordinary
    /// isolated tests use an in-memory KEK, while persistent tests opt in separately.
    static let testRootEnvironmentKey = PrefixCacheTestEnvironment.testRootKey
    /// Testbed-only persistent key opt-in inside an accepted isolated root.
    static let testPersistentKeyEnvironmentKey = PrefixCacheTestEnvironment.testPersistentKey

    static let testOnlyEnvironmentKeys: Set<String> = PrefixCacheTestEnvironment.keys

    #if DEBUG
    /// Tests stand in for a release build (`false`) or a debug build (`true`). Debug builds only: a release build
    /// has no way to honor the test settings from the process environment.
    @TaskLocal static var readsProcessTestEnvironmentForTesting: Bool?
    #endif

    /// Whether the default `ProcessInfo.processInfo.environment` fallback honors
    /// test-only SSD cache overrides (`PrefixCacheTestEnvironment.honoredInThisBuild`).
    /// Release builds strip them from ambient process environments on production
    /// serving paths, and their `darkbloom` refuses to start while any is set;
    /// explicit in-process `environment:` dictionaries work unchanged in all builds.
    static var readsProcessTestEnvironmentInThisBuild: Bool {
        #if DEBUG
        if let readsProcessTestEnvironmentForTesting { return readsProcessTestEnvironmentForTesting }
        #endif
        return PrefixCacheTestEnvironment.honoredInThisBuild
    }

    static func sanitizedProcessEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment,
        readsTestEnvironment: Bool = SSDPrefixCacheFactory.readsProcessTestEnvironmentInThisBuild
    ) -> [String: String] {
        guard !readsTestEnvironment else { return environment }
        return environment.filter { !testOnlyEnvironmentKeys.contains($0.key) }
    }

    static func cacheDirectory(
        modelId: String,
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment()
    ) -> URL {
        let modelKey = SHA256.hash(data: Data(modelId.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(12)
        return cacheRootDirectory(environment: environment)
            .appendingPathComponent(String(modelKey), isDirectory: true)
    }

    static func cacheRootDirectory(
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment()
    ) -> URL {
        if let root = isolatedTestRoot(environment: environment) { return root }
        return CacheStorage.root(for: CacheStorage.settings)
    }

    static func startWholeRootMaintenance(
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment(),
        intervalSeconds: Int = 60
    ) {
        guard isolatedTestRoot(environment: environment) != nil
            || (try? CacheStorage.validateSelection()) != nil else { return }
        let root = cacheRootDirectory(environment: environment)
        let ttl = SSDPrefixCachePolicy.ttlSeconds(environment: environment)
        SSDWholeRootMaintainer.shared.startPeriodicMaintenance(
            root: root,
            ttlSeconds: ttl,
            intervalSeconds: intervalSeconds,
            nowSeconds: { Int64(Date().timeIntervalSince1970) },
            budgetBytes: {
                PrefixCachePolicy.ssdDiskBudgetBytes(
                    environment: ProcessInfo.processInfo.environment,
                    freeBytes: PrefixCachePolicy.volumeFreeBytes(at: root),
                    existingCacheBytes: SSDWholeRootMaintainer.shared.existingBytes(under: root))
            })
    }

    static func stopWholeRootMaintenance() {
        SSDWholeRootMaintainer.shared.stopPeriodicMaintenance(root: cacheRootDirectory())
    }

    static func ephemeralAllowed(environment: [String: String]) -> Bool {
        let raw = DeveloperSwitch.prefixCacheAllowEphemeral.value(environment: environment)?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
    }

    static func isolatedTestRoot(environment: [String: String]) -> URL? {
        guard ephemeralAllowed(environment: environment),
            let raw = DeveloperSwitch.prefixCacheTestRoot.value(environment: environment)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
    }

    static func loadKeyMaterial(
        environment: [String: String],
        persistentTestNamespace: SSDPersistentTestKeyNamespace? = nil,
        persistentLoader: SSDCacheKeyMaterial.PersistentLoader? = nil
    ) async throws -> SSDCacheKeyMaterial {
        try persistentTestNamespace?.validate(environment: environment)
        return try await SSDCacheKeyMaterial.load(
            environment: environment,
            persistentTestNamespace: persistentTestNamespace,
            persistentLoader: persistentLoader)
    }

    /// An explicit offline restart benchmark can use the normal KEK with its
    /// isolated root. Ordinary isolated tests stay ephemeral and never prompt
    /// for Secure Enclave access. This flag is not forwarded to LaunchAgents.
    static func forceEphemeralKey(environment: [String: String]) -> Bool {
        guard isolatedTestRoot(environment: environment) != nil else { return false }
        return DeveloperSwitch.prefixCacheTestPersistentKey.value(environment: environment) != "1"
    }

    /// Build the SSD tier for a supported model slot. Reusable ciphertext is
    /// permitted only when it can be bound to the verified hash of the live
    /// weights. A missing/blank hash disables the tier instead of degrading to
    /// a model-id binding that could survive a weight replacement.
    static func make(
        modelId: String,
        promptContractID: String,
        weightHash: String?,
        layerKinds: [CBv2LayerKind],
        prefixReuseCapability: CBv2PrefixReuseCapability,
        kvBudget: GlobalKVCacheBudget?,
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment(),
        persistentTestNamespace: SSDPersistentTestKeyNamespace? = nil,
        build: PrefixCachePolicy.CheckpointBuild = .current(),
        onConstructionFailure:
            (@Sendable (SSDPrefixCacheConstructionFailure) -> Void)? = nil
    ) async -> SSDPrefixCache? {
        guard let weightHash = verifiedWeightHash(weightHash) else {
            onConstructionFailure?(.missingWeightHash)
            #if canImport(os)
            logger.warning(
                "ssd prefix cache disabled for \(modelId, privacy: .public): verified live weight hash unavailable")
            #endif
            return nil
        }
        guard prefixReuseCapability.isSupported else {
            onConstructionFailure?(.unsupportedPlan)
            #if canImport(os)
            logger.info(
                "ssd prefix cache disabled for \(modelId, privacy: .public): prefix reuse unsupported (\(prefixReuseCapability.unsupportedReason?.rawValue ?? "unknown", privacy: .public), backend=\(prefixReuseCapability.backend.rawValue, privacy: .public))")
            #endif
            return nil
        }
        do {
            try persistentTestNamespace?.validate(environment: environment)
        } catch {
            onConstructionFailure?(.keyUnavailable)
            return nil
        }
        let wholeRoot = cacheRootDirectory(environment: environment)
        let dir = cacheDirectory(modelId: modelId, environment: environment)
        do {
            if isolatedTestRoot(environment: environment) == nil {
                try CacheStorage.validateSelection()
            }
            try SSDBlockStore.prepareModelRoot(
                dedicatedRoot: wholeRoot,
                modelRoot: dir)
        } catch {
            onConstructionFailure?(.unsafePath)
            #if canImport(os)
            logger.warning(
                "ssd prefix cache disabled for \(modelId, privacy: .public): unsafe cache path (\(String(describing: error), privacy: .public))")
            #endif
            return nil
        }
        // KEK: SE-wrapped + Keychain-persisted (files must survive restart
        // — restart warmth is the feature). Same construction + escape
        // hatch as the legacy tier. Network serving uses a process-only key
        // instead (`SSDCacheKeyScope`) and has no restart warmth.
        let material: SSDCacheKeyMaterial
        let forceEphemeral = isolatedTestRoot(environment: environment) != nil
        do {
            material = try await loadKeyMaterial(
                environment: environment, persistentTestNamespace: persistentTestNamespace)
        } catch SSDCacheKeyMaterial.Failure.ephemeralKeyUnavailable {
            onConstructionFailure?(.ephemeralKeyUnavailable)
            return nil
        } catch {
            onConstructionFailure?(.keyUnavailable)
            #if canImport(os)
            logger.warning(
                "ssd prefix cache disabled for \(modelId, privacy: .public): KEK unavailable (\(String(describing: error), privacy: .public))")
            #endif
            return nil
        }
        let kekKey = material.key
        let usedEphemeral = material.ephemeral
        if usedEphemeral {
            #if canImport(os)
            if forceEphemeral {
                logger.warning(
                    "ssd prefix cache (\(modelId, privacy: .public)): isolated TEST root with ephemeral in-memory KEK — files do not survive process exit")
            } else if SSDCacheKeyScope.networkServing {
                logger.info(
                    "ssd prefix cache (\(modelId, privacy: .public)): network serving uses a key held only by this process — files do not survive restart")
            } else {
                logger.warning(
                    "ssd prefix cache (\(modelId, privacy: .public)): EPHEMERAL in-memory KEK (DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL) — files do not survive restart; TEST/STRESS ONLY")
            }
            #endif
        }

        let blockSize = PrefixCachePolicy.blockSize
        guard PromptContractIdentity.blockHashVersion == CBv2BlockHasher.version,
            PromptContractIdentity.blockSize == UInt32(blockSize)
        else {
            onConstructionFailure?(.blockContractMismatch)
            #if canImport(os)
            logger.warning(
                "ssd prefix cache disabled for \(modelId, privacy: .public): prompt-contract/block-hasher binary mismatch")
            #endif
            return nil
        }
        let layoutEpoch = PrefixCachePolicy.attentionCheckpointEpoch(build: build,
            layout: SSDBlockStore.layoutEpoch(blockSize: blockSize, layerKinds: layerKinds),
            environment: environment, processEnvironment: SDKFeatureDefaults.processEnvironment(
                // Qwen4 models keep complete checkpoints, never attention blocks.
                modelID: modelId, modelType: SDKFeatureDefaults.otherFamilyType))
        let keyFingerprint = HMAC<SHA256>.authenticationCode(
            for: Data("darkbloom-cache-epoch-key-binding-v1".utf8),
            using: kekKey
        ).map { String(format: "%02x", $0) }.joined()
        let epochStore: SSDCacheEpochStore
        do {
            epochStore = try SSDCacheEpochStore(
                root: dir,
                binding: SSDCacheEpochStore.Binding(
                    modelId: modelId,
                    modelAggregateHash: weightHash,
                    promptContractId: promptContractID,
                    blockHashVersion: CBv2BlockHasher.version,
                    blockSize: blockSize,
                    layoutEpoch: layoutEpoch,
                    keyFingerprint: keyFingerprint))
        } catch {
            onConstructionFailure?(.epochUnavailable)
            #if canImport(os)
            logger.warning(
                "ssd prefix cache disabled for \(modelId, privacy: .public): cache epoch unavailable (\(String(describing: error), privacy: .public))")
            #endif
            return nil
        }
        // WS-4.2 sidecars: the operator knob plus a layout that tiles into
        // whole blocks. This drives the write and read paths, so the format
        // and the corpus stay exercised. It deliberately does NOT move the
        // replay bound — no row in this repo can install a restored window,
        // so a boundary with complete sidecars still replays in full and a
        // collapsed bound would advertise savings the adopter cannot deliver
        // (see `PrefixCachePolicy.adoptionBoundTokens`).
        let windowSidecar =
            SSDPrefixCachePolicy.windowSidecarEnabled(environment: environment)
            ? SSDWindowSidecarGeometry.derive(layerKinds: layerKinds, blockSize: blockSize)
            : nil
        let adoptionBoundTokens = prefixReuseCapability.conservativeReplayBoundTokens
        let config = SSDPrefixCache.Config(
            modelId: modelId,
            promptContractID: promptContractID,
            weightHash: weightHash,
            blockSize: blockSize,
            adoptionBoundTokens: adoptionBoundTokens,
            nominalFullKVBytesPerToken: prefixReuseCapability.fullKVBytesPerToken,
            layoutEpoch: layoutEpoch,
            epochStore: epochStore,
            root: dir,
            dedicatedRoot: wholeRoot,
            ttlSeconds: SSDPrefixCachePolicy.ttlSeconds(environment: environment),
            ttlMode: SSDPrefixCachePolicy.ttlMode(environment: environment),
            minEffectiveTokens: PrefixCachePolicy.minEffectiveTokens(
                capability: prefixReuseCapability,
                adoptionBoundTokens: adoptionBoundTokens,
                environment: environment),
            maxStageBytes: SSDPrefixCachePolicy.maxStageBytes(environment: environment),
            maxStageMillis: SSDPrefixCachePolicy.maxStageMillis(environment: environment),
            windowSidecar: windowSidecar,
            nowSeconds: { Int64(Date().timeIntervalSince1970) })
        let maxWriteBytesPerDay = SSDPrefixCachePolicy.maxWriteBytesPerDay(environment: environment)
        let writeBudget: SSDWriteBudget?
        do {
            writeBudget = try CacheStorage.makeWriteBudget(
                maxWriteBytesPerDay: maxWriteBytesPerDay,
                payloadRoot: wholeRoot,
                isolated: isolatedTestRoot(environment: environment) != nil)
        } catch {
            onConstructionFailure?(.writeBudgetUnavailable)
            return nil
        }
        let sharedAccount = SSDPrefixCachePolicy.sharedWriteBudget(environment: environment)
            ? SSDWriteSharedBudgetRegistry.shared.account(
                root: wholeRoot,
                capBytesPerDay: maxWriteBytesPerDay,
                repeatReserveFraction: 0,
                writeBudget: writeBudget)
            : nil
        let cache = SSDPrefixCache(
            config: config,
            kekKey: kekKey,
            kvBudget: kvBudget,
            maxWriteBytesPerDay: maxWriteBytesPerDay,
            writeBudget: writeBudget,
            sharedWriteBudgetAccount: sharedAccount,
            strictFsync: SSDPrefixCachePolicy.strictFsync(environment: environment),
            diskBudgetBytes: { [wholeRoot, dir] in
                PrefixCachePolicy.ssdDiskBudgetBytes(
                    environment: ProcessInfo.processInfo.environment,
                    freeBytes: PrefixCachePolicy.volumeFreeBytes(at: dir),
                    existingCacheBytes: SSDWholeRootMaintainer.shared.existingBytes(under: wholeRoot))
            },
            maintainWholeRoot: { [wholeRoot, dir] in
                _ = SSDWholeRootMaintainer.shared.maintain(
                    root: wholeRoot,
                    ttlSeconds: SSDPrefixCachePolicy.ttlSeconds(
                        environment: ProcessInfo.processInfo.environment),
                    nowSeconds: Int64(Date().timeIntervalSince1970),
                    budgetBytes: PrefixCachePolicy.ssdDiskBudgetBytes(
                        environment: ProcessInfo.processInfo.environment,
                        freeBytes: PrefixCachePolicy.volumeFreeBytes(at: dir),
                        existingCacheBytes: SSDWholeRootMaintainer.shared.existingBytes(under: wholeRoot)))
            })
        cache.startBackgroundTasks()
        startWholeRootMaintenance(environment: environment)
        #if canImport(os)
        logger.info(
            "ssd prefix cache active for \(modelId, privacy: .public) at \(dir.path, privacy: .public): strategy \(prefixReuseCapability.strategy?.rawValue ?? "none", privacy: .public), backend \(prefixReuseCapability.backend.rawValue, privacy: .public), ttl \(config.ttlSeconds)s sliding, box-wide disk budget \(PrefixCachePolicy.ssdDiskBudgetBytes(environment: environment, freeBytes: PrefixCachePolicy.volumeFreeBytes(at: dir), existingCacheBytes: SSDWholeRootMaintainer.shared.existingBytes(under: wholeRoot))) B, replay bound \(config.adoptionBoundTokens) tok — HMAC-keyed names (T-041 leak #2 closed), no memory carve")
        #endif
        return cache
    }

    static func verifiedWeightHash(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
