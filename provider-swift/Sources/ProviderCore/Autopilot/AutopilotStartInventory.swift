import Foundation

/// The start path's Autopilot inventory under saved consent: the persisted
/// selection as before, plus each cached build that is a verified current
/// catalog build this machine can run. When the catalog cannot be fetched, a
/// build recorded in `AutopilotDownloadLedger` stays while its bytes still
/// hash to the recorded value. Verification reuses the start path's single
/// weight-hash pass rather than reading every build twice.
public struct AutopilotStartInventory: Sendable {
    public let settings: ModelAutopilotSettings
    /// The catalog by build ID; nil when it could not be fetched.
    public let catalog: [String: CatalogModel]?
    public let recordedDownloads: [String: String]
    public let memoryGb: Double
    public let runtimeCapabilities: Set<ProviderRuntimeCapability>
    public let localOnlyModelIDs: Set<String>

    public init(settings: ModelAutopilotSettings, catalog: [CatalogModel]?, recordedDownloads: [String: String],
                memoryGb: Double, runtimeCapabilities: Set<ProviderRuntimeCapability>,
                localOnlyModelIDs: Set<String> = []) {
        self.settings = settings
        self.catalog = catalog.map { Dictionary($0.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
        self.recordedDownloads = recordedDownloads
        self.memoryGb = memoryGb
        self.runtimeCapabilities = runtimeCapabilities
        if let catalog {
            self.localOnlyModelIDs = localOnlyModelIDs.union(LocalOnlyCatalogStore.localOnlyModelIDs(from: catalog))
        } else {
            self.localOnlyModelIDs = localOnlyModelIDs
        }
    }

    /// Fetches the text catalog the opt-in picker reads (bounded by the
    /// catalog client's timeout) and the download ledger beside the config.
    /// Either may be missing.
    public static func load(settings: ModelAutopilotSettings, coordinatorURL: String, configDirectory: URL,
                            memoryGb: Double, runtimeCapabilities: Set<ProviderRuntimeCapability>) async -> Self {
        let catalog = try? await ModelCatalogClient(coordinatorURL: coordinatorURL).fetchCatalog(typeFilter: "text")
        let localOnlyIDs: Set<String>
        if let catalog {
            localOnlyIDs = LocalOnlyCatalogStore.localOnlyModelIDs(from: catalog)
            LocalOnlyCatalogStore.write(localOnlyIDs, to: configDirectory)
        } else {
            localOnlyIDs = LocalOnlyCatalogStore.read(from: configDirectory)
        }
        let ledger = AutopilotDownloadLedger.read(from: AutopilotDownloadLedger.url(configDirectory: configDirectory))
        return Self(settings: settings, catalog: catalog, recordedDownloads: ledger.weightHashes,
                    memoryGb: memoryGb, runtimeCapabilities: runtimeCapabilities,
                    localOnlyModelIDs: localOnlyIDs)
    }

    /// Whether a local build is worth hashing for the set.
    public func isCandidate(_ model: ModelInfo) -> Bool {
        guard settings.hasConsent,
              ModelRuntimeRequirements.isNetworkEligible(
                  modelID: model.id, modelType: model.modelType,
                  catalogEntry: catalog?[model.id], localOnlyModelIDs: localOnlyModelIDs,
                  available: runtimeCapabilities) else { return false }
        if settings.allows(model.id) { return true }
        guard AutopilotModelSet.isReportableID(model.id) else { return false }
        if let catalog {
            return catalog[model.id].map {
                AutopilotBuildEligibility.allowsCachedBuild(model, entry: $0, memoryGb: memoryGb,
                    runtimeCapabilities: runtimeCapabilities)
            } ?? false
        }
        return recordedDownloads[model.id] != nil
            && AutopilotBuildEligibility.allowsScannedBuild(model, memoryGb: memoryGb)
    }

    /// Cached candidates the start path does not hash: the provider verifies
    /// them in the background after registration, so start time does not
    /// grow with the cache (`ProviderLoop.startAutopilotCandidateVerification`).
    public struct Pending: Sendable {
        public let rule: AutopilotStartInventory
        public let models: [ModelInfo]

        public init(rule: AutopilotStartInventory, models: [ModelInfo]) {
            self.rule = rule
            self.models = models
        }
    }

    /// The local candidates outside `hashed`, deduplicated by ID.
    public func pending(local: [ModelInfo], hashed: Set<String>) -> Pending {
        var seen = hashed
        return Pending(rule: self, models: local.filter { isCandidate($0) && seen.insert($0.id).inserted })
    }

    /// Builds the operator's own download completed while the provider runs.
    /// Each is a candidate of this start rule (`isCandidate`) through its
    /// catalog test only: not in the set yet, not an ordinary build, not in the
    /// persisted selection and not a recorded Autopilot download. It was not
    /// published or activated by this process (`publishedHere`), so it is never
    /// a coordinator-initiated download. Its snapshot carries the downloader's
    /// revision receipt, so it is complete (`completedSnapshot` returns that
    /// snapshot's key, nil without one). Each snapshot is tried once (`tried`).
    /// The caller verifies them exactly as the start path's background
    /// verification does (`inventory(from:)`). Without the catalog there are
    /// none.
    public func operatorDownloadCandidates(
        local: [ModelInfo], inSet: Set<String>, ordinary: Set<String>, tried: [String: String],
        publishedHere: (String) -> Bool, completedSnapshot: (String) -> String?
    ) -> (pending: Pending, keys: [String: String]) {
        var keys: [String: String] = [:]
        let models = local.filter { model in
            guard catalog != nil, keys[model.id] == nil, !inSet.contains(model.id), !ordinary.contains(model.id),
                  !settings.allows(model.id), recordedDownloads[model.id] == nil,
                  !publishedHere(model.id), isCandidate(model),
                  let key = completedSnapshot(model.id), tried[model.id] != key else { return false }
            keys[model.id] = key
            return true
        }
        return (Pending(rule: self, models: models), keys)
    }

    /// The hashed candidates that belong to the set, capped like the report.
    public func inventory(from hashed: [ModelInfo]) -> [ModelInfo] {
        let verified = hashed.filter { model in
            guard isCandidate(model), let hash = model.weightHash, !hash.isEmpty else { return false }
            if settings.allows(model.id) { return true }
            if let catalog {
                return catalog[model.id].map {
                    AutopilotBuildEligibility.isCurrentCatalogBuild(weightHash: hash, entry: $0)
                } ?? false
            }
            return recordedDownloads[model.id] == hash
        }
        let members = Set(AutopilotModelSet.effective(selected: settings.selectedModels,
            cached: verified.map(\.id).filter { !settings.allows($0) }))
        var seen = Set<String>()
        return verified.filter { members.contains($0.id) && seen.insert($0.id).inserted }
    }
}
