import Foundation
import ProviderCoreFoundation

protocol SpecDecCatalogLooking: Sendable {
    func cachedModel(id: String) async -> CatalogModel?
    func model(id: String) async throws -> CatalogModel?
    /// Bypass the cache and refetch the catalog. Used when a CACHED entry is
    /// suspected stale (present, but without usable `spec_dec` metadata) so a
    /// coordinator that adds spec-dec to an existing model id can roll out
    /// without a provider restart. New builds get new ids and refresh through
    /// the ordinary `model(id:)` miss path.
    func freshModel(id: String) async throws -> CatalogModel?
    /// The catalog manifest of `id`'s active revision, served from cache
    /// while its aggregate is `aggregateSHA256`. Nil when the catalog has no
    /// manifest for the model; throws when none can be fetched.
    func manifest(id: String, aggregateSHA256: String) async throws -> ModelManifest?
}

extension SpecDecCatalogLooking {
    func cachedModel(id: String) async -> CatalogModel? { nil }
    func manifest(id: String, aggregateSHA256: String) async throws -> ModelManifest? { nil }
    func freshModel(id: String) async throws -> CatalogModel? {
        try await model(id: id)
    }
}

actor SpecDecCatalogLookup: SpecDecCatalogLooking {
    private let client: ModelCatalogClient
    private var cached: [String: CatalogModel]?
    private var manifests: [String: ModelManifest] = [:]

    init(coordinatorURL: String, urlSession: URLSession = CoordinatorURLSession.shared) {
        self.client = ModelCatalogClient(coordinatorURL: coordinatorURL, urlSession: urlSession)
    }

    func cachedModel(id: String) -> CatalogModel? {
        cached?[id]
    }

    func model(id: String) async throws -> CatalogModel? {
        if let model = cached?[id] { return model }
        // Refresh on a miss so a provider that stays up across a newly
        // published desired build can resolve that build's immutable pointer.
        return try await freshModel(id: id)
    }

    func freshModel(id: String) async throws -> CatalogModel? {
        let models = try await client.fetchCatalog()
        // ModelCatalogClient rejects oversized/unbounded responses before this
        // actor can retain them.
        let indexed = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        cached = indexed
        return indexed[id]
    }

    func manifest(id: String, aggregateSHA256: String) async throws -> ModelManifest? {
        if let manifest = manifests[id], manifest.aggregateSHA256.lowercased() == aggregateSHA256.lowercased() {
            return manifest
        }
        let manifest: ModelManifest
        do {
            manifest = try await client.fetchManifest(modelID: id)
        } catch ModelCatalogError.http(404, _) {
            return nil
        }
        manifests[id] = manifest
        return manifest
    }
}

/// One target-independent artifact funnel shared by coordinator-serving and
/// standalone slots. It never loads model weights and never throws.
actor SpecDecArtifactFunnel {
    struct Request: Sendable {
        let modelId: String
        let modelType: String?
        let enabled: Bool
        let localPath: String?
        /// Already-verified target checkpoint directory. Qwen combined
        /// artifacts may carry their assistant inline in the same indexed
        /// shards; nil preserves the external Gemma assistant flow.
        let modelDirectory: URL?
        /// The caller's ONE authoritative declaration probe for
        /// `modelDirectory`, taken at the same moment `enabled` was computed.
        /// The funnel never re-probes: a second read racing a config change
        /// could flip an embedded-only `auto` decision into a catalog
        /// resolution the mode does not permit.
        let inlineDeclaration: SpecDecStore.InlineDeclarationProbe
        let allowDownload: Bool
        let environment: [String: String]

        init(
            modelId: String,
            modelType: String?,
            enabled: Bool,
            localPath: String?,
            modelDirectory: URL? = nil,
            inlineDeclaration: SpecDecStore.InlineDeclarationProbe = .absent,
            allowDownload: Bool,
            environment: [String: String]
        ) {
            self.modelId = modelId
            self.modelType = modelType
            self.enabled = enabled
            self.localPath = localPath
            self.modelDirectory = modelDirectory
            self.inlineDeclaration = inlineDeclaration
            self.allowDownload = allowDownload
            self.environment = environment
        }
    }

    private let resolver: SpecDecResolver
    private let catalog: (any SpecDecCatalogLooking)?
    private struct Prefetch {
        let id: UUID
        let task: Task<Void, Never>
    }
    private var prefetches: [String: Prefetch] = [:]
    private var prefetchFailures: [String: MTPFallbackReason] = [:]
    private var prefetchFailureCounts: [String: Int] = [:]
    private var prefetchRetryAfter: [String: ContinuousClock.Instant] = [:]
    /// Injectable only for deterministic retry tests; production uses bounded
    /// jitter to avoid synchronized retries across independently upgrading Macs.
    var retryClock: @Sendable () -> ContinuousClock.Instant = { .now }
    var retryDelay: @Sendable (Int) -> Duration = { failureCount in
        let ceiling = min(300, 15 * (1 << min(max(0, failureCount - 1), 5)))
        return .seconds(Int.random(in: max(1, ceiling * 3 / 4)...ceiling))
    }

    private let maximumPrefetches = 2
    private var isShutdown = false
    private var shutdownTasks: [Task<Void, Never>] = []
    /// Cooldown for stale-entry catalog refreshes so a model that is
    /// permanently missing spec-dec metadata cannot make every load attempt
    /// refetch the catalog. Internal-settable for tests.
    var catalogRefreshCooldown: Duration = .seconds(600)
    private var catalogRefreshedAt: [String: ContinuousClock.Instant] = [:]

    init(resolver: SpecDecResolver, catalog: (any SpecDecCatalogLooking)?) {
        self.resolver = resolver
        self.catalog = catalog
    }

    /// Populate only the small catalog metadata cache before startup model
    /// loads. The deadline is intentionally short and fail-open; target loads
    /// never await catalog or artifact network I/O themselves.
    @discardableResult
    func prewarmCatalog(
        modelId: String,
        timeout: Duration,
        forceRefresh: Bool = false,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await taskSleep(duration)
        }
    ) async -> Bool {
        guard !isShutdown, let catalog else { return false }
        return await Self.firstResult(within: timeout, otherwise: false, sleep: sleep) {
            do {
                _ = try await (forceRefresh ? catalog.freshModel(id: modelId) : catalog.model(id: modelId))
                return true
            } catch {
                return false
            }
        }
    }

    enum CatalogManifest: Equatable, Sendable {
        case manifest(ModelManifest)
        /// The catalog has no manifest for the model.
        case absent
        /// No catalog answer before the deadline.
        case unavailable
    }

    /// The catalog manifest of `modelId`'s active revision (see
    /// `SpecDecCatalogLooking.manifest`), within `timeout`.
    func catalogManifest(modelId: String, aggregateSHA256: String, timeout: Duration) async -> CatalogManifest {
        guard !isShutdown, let catalog else { return .unavailable }
        return await Self.firstResult(within: timeout, otherwise: .unavailable, sleep: taskSleep) {
            do {
                let manifest = try await catalog.manifest(id: modelId, aggregateSHA256: aggregateSHA256)
                return manifest.map(CatalogManifest.manifest) ?? .absent
            } catch {
                return .unavailable
            }
        }
    }

    /// `operation`'s result, or `fallback` once `sleep(timeout)` returns or
    /// throws first. The loser is cancelled.
    private static func firstResult<T: Sendable>(
        within timeout: Duration, otherwise fallback: T,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        _ operation: @escaping @Sendable () async -> T
    ) async -> T {
        await withTaskGroup(of: T.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await sleep(timeout)
                return fallback
            }
            let result = await group.next() ?? fallback
            group.cancelAll()
            return result
        }
    }

    /// The cached catalog entry only; never network I/O.
    func cachedCatalogModel(id: String) async -> CatalogModel? {
        guard !isShutdown else { return nil }
        return await catalog?.cachedModel(id: id)
    }

    func prepare(_ request: Request) async -> SpecDecPreparation {
        guard !isShutdown else {
            return .init(
                artifact: nil,
                status: .disabled(.catalogUnavailable, configured: request.enabled))
        }
        guard Self.killSwitchEnabled(environment: request.environment) else {
            return .init(
                artifact: nil,
                status: .disabled(
                    .killSwitchDisabled,
                    configured: request.enabled))
        }
        guard request.enabled else {
            return .init(artifact: nil, status: .disabled(.configDisabled, configured: false))
        }
        if Self.isInlineTarget(modelType: request.modelType),
            let directory = request.modelDirectory,
            request.inlineDeclaration.mayDeclareEmbeddedArtifact
        {
            switch SpecDecStore.inspectInlineArtifact(directory: directory) {
            case .failure:
                // The store already logged the concrete reason and file path.
                return .init(
                    artifact: nil,
                    status: .disabled(.inlineArtifactInvalid, configured: true))
            case .success(let artifact):
                return .init(artifact: artifact, status: .candidate(artifact))
            }
        }
        let isBonsai9B = Bonsai9BModelPolicy.matches(
            modelId: request.modelId, modelType: request.modelType)
        // Muse Glimmer's DFlash drafter, for the exact identity only. Its
        // loader checks the bytes a second time against the SDK's pin.
        let isMuseGlimmer = MuseGlimmerModelPolicy.matches(
            modelId: request.modelId, modelType: request.modelType)
        guard Self.isGemma4Target(modelType: request.modelType)
            || Self.isInlineTarget(modelType: request.modelType)
            || isBonsai9B || isMuseGlimmer
        else {
            return .init(artifact: nil, status: .disabled(.targetUnsupported, configured: true))
        }

        // An explicitly configured local artifact is authoritative. An invalid
        // local override falls back to target-only rather than silently fetching
        // and activating a different assistant from the catalog.
        if let rawPath = request.localPath?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawPath.isEmpty
        {
            guard let artifact = SpecDecStore.inspectLocalArtifact(path: rawPath) else {
                return .init(
                    artifact: nil,
                    status: .disabled(.localArtifactInvalid, configured: true))
            }
            return .init(artifact: artifact, status: .candidate(artifact))
        }

        guard let catalog else {
            return .init(
                artifact: nil,
                status: .disabled(.catalogDisabled, configured: true))
        }

        guard let model = await catalog.cachedModel(id: request.modelId) else {
            if request.allowDownload {
                scheduleCatalogPrefetch(modelId: request.modelId, catalog: catalog, refresh: false)
            }
            return .init(
                artifact: nil,
                status: .disabled(
                    prefetchFailures[request.modelId] ?? .artifactNotCached,
                    configured: true))
        }
        // Loading paths only inspect verified local state. Any optional network
        // work is owned by this funnel so shutdown can cancel it promptly.
        let resolution = await resolver.resolve(model: model, allowDownload: false)
        if resolution.reason == .artifactNotCached, request.allowDownload {
            scheduleArtifactPrefetch(modelId: request.modelId, model: model)
        } else if let reason = resolution.reason,
            reason == .metadataMissing || reason == .metadataMalformed,
            request.allowDownload
        {
            // The cached catalog entry exists but carries no usable spec_dec.
            // The coordinator may have added it after this cache filled, so
            // refresh (cooldown-gated) instead of staying stuck until restart.
            scheduleCatalogPrefetch(modelId: request.modelId, catalog: catalog, refresh: true)
        }
        guard let artifact = resolution.artifact else {
            return .init(
                artifact: nil,
                status: .disabled(resolution.reason ?? .publicationFailed, configured: true))
        }
        return .init(artifact: artifact, status: .candidate(artifact))
    }

    /// Number of in-flight prefetch/refresh tasks (test observability).
    var prefetchInFlightForTesting: Int { prefetches.count }

    func shutdown() async {
        if isShutdown {
            for task in shutdownTasks { await task.value }
            return
        }
        // Terminal before the first suspension: reentrant prepare calls and
        // tasks returning from catalog lookup cannot enqueue successor work.
        isShutdown = true
        let tasks = prefetches.values.map(\.task)
        shutdownTasks = tasks
        prefetches.removeAll()
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        shutdownTasks.removeAll()
    }

    /// Both a cache miss and a suspected stale entry fetch catalog metadata,
    /// then use the same owned artifact transfer. Forced refreshes additionally
    /// consume the catalog cooldown before scheduling their task.
    private func scheduleCatalogPrefetch(
        modelId: String,
        catalog: any SpecDecCatalogLooking,
        refresh: Bool
    ) {
        guard !isShutdown,
            prefetches[modelId] == nil,
            prefetchRetryAfter[modelId].map({ retryClock() >= $0 }) ?? true,
            prefetches.count < maximumPrefetches
        else {
            return
        }
        if refresh {
            let now = ContinuousClock.now
            if let last = catalogRefreshedAt[modelId], now - last < catalogRefreshCooldown {
                return
            }
            catalogRefreshedAt[modelId] = now
        }
        let id = UUID()
        let resolver = self.resolver
        let task = Task {
            let reason: MTPFallbackReason?
            do {
                let model = try await (refresh
                    ? catalog.freshModel(id: modelId) : catalog.model(id: modelId))
                guard let model else {
                    self.finishPrefetch(
                        modelId: modelId, id: id, reason: .catalogModelMissing)
                    return
                }
                guard self.prefetchMayContinue(modelId: modelId, id: id) else {
                    return
                }
                let result = await resolver.prefetch(model: model)
                reason = result.artifact == nil ? result.reason : nil
            } catch {
                reason = .catalogUnavailable
            }
            self.finishPrefetch(modelId: modelId, id: id, reason: reason)
        }
        prefetches[modelId] = Prefetch(id: id, task: task)
    }

    private func scheduleArtifactPrefetch(modelId: String, model: CatalogModel) {
        guard !isShutdown,
            prefetches[modelId] == nil,
            prefetchRetryAfter[modelId].map({ retryClock() >= $0 }) ?? true,
            prefetches.count < maximumPrefetches
        else {
            return
        }
        let id = UUID()
        let resolver = self.resolver
        let task = Task {
            let result = await resolver.prefetch(model: model)
            self.finishPrefetch(
                modelId: modelId,
                id: id,
                reason: result.artifact == nil ? result.reason : nil)
        }
        prefetches[modelId] = Prefetch(id: id, task: task)
    }

    private func prefetchMayContinue(modelId: String, id: UUID) -> Bool {
        !isShutdown && prefetches[modelId]?.id == id
    }

    private func finishPrefetch(
        modelId: String,
        id: UUID,
        reason: MTPFallbackReason?
    ) {
        guard prefetches[modelId]?.id == id else { return }
        prefetches.removeValue(forKey: modelId)
        if let reason {
            prefetchFailures[modelId] = reason
            let count = min(6, (prefetchFailureCounts[modelId] ?? 0) + 1)
            prefetchFailureCounts[modelId] = count
            prefetchRetryAfter[modelId] = retryClock().advanced(by: retryDelay(count))
        } else {
            prefetchFailures.removeValue(forKey: modelId)
            prefetchFailureCounts.removeValue(forKey: modelId)
            prefetchRetryAfter.removeValue(forKey: modelId)
        }
    }

    static func isGemma4Target(modelType: String?) -> Bool {
        EngineV2SupportedModels.isGemma4Target(modelType: modelType)
    }

    static func isQwen35Target(modelType: String?) -> Bool {
        guard let modelType = modelType?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return modelType == "qwen3_5" || modelType == "qwen3_5_moe"
    }

    static func isInlineQwenTarget(modelType: String?) -> Bool {
        isQwen35Target(modelType: modelType) || isQwen4ExpTarget(modelType: modelType)
    }

    static func isQwen4ExpTarget(modelType: String?) -> Bool {
        guard let modelType = modelType?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return modelType == "qwen4_exp" || modelType == "qwen4_exp_text"
            || modelType == "qwen4_moe" || modelType == "qwen4_moe_text"
    }

    static func isInlineTarget(modelType: String?) -> Bool {
        isInlineQwenTarget(modelType: modelType)
            || modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "nemotron_h"
            || Inkling2ModelIdentity.isNativeType(modelType)
    }
    static func killSwitchEnabled(environment: [String: String]) -> Bool {
        guard let raw = environment["DARKBLOOM_CBV2_MTP"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty
        else { return true }
        return !["0", "false", "no", "off"].contains(raw)
    }
}
