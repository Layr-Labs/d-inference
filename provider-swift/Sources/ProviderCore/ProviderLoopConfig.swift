import Foundation

/// Immutable configuration handed to `ProviderLoop` at construction.
///
/// Split out of `ProviderLoop.swift` so the loop file holds the actor and its
/// behavior, not its value-type inputs.
public struct ProviderLoopConfig: Sendable {
    public let coordinatorURL: String
    public let hardware: HardwareInfo
    public let models: [ModelInfo]
    /// Verified cached candidates, separate from ordinary serving permission.
    public let autopilotInventory: [ModelInfo]
    /// Cached catalog builds to verify in the background before they join the
    /// Autopilot set; nil without saved consent.
    public let autopilotPendingCandidates: AutopilotStartInventory.Pending?
    public let config: ProviderConfig
    /// The running CLI's resolved config; nil for embedded/test instances.
    public let configPath: URL?
    public let authToken: String?
    public let runtimeHashes: RuntimeHashes?
    public let runtimeCapabilities: Set<ProviderRuntimeCapability>
    public let modelHashes: [String: String]
    /// Snapshot fingerprints captured at the same time as `modelHashes` (see
    /// `WeightHasher.snapshotFingerprint`). Seeding these lets the first
    /// `ensureModelLoaded` skip a full re-read of weights that were already
    /// hashed at startup; without them the first load re-hashes every byte.
    public let modelHashFingerprints: [String: String]
    /// When set, the provider also serves a local OpenAI-compatible HTTP
    /// endpoint off the SAME loaded models it serves to the coordinator
    /// (unified mode). nil = coordinator-only (the default).
    public let localEndpoint: LocalInferenceHTTPConfig?
    /// Restrictive registration role. The default stays ordinary solo; the
    /// control-only cluster member role is reachable only by an explicit
    /// configuration that also constructs the member control owner. It grants
    /// no trust or model capability by itself.
    public let executionRole: ProviderExecutionRole
    /// Whether an accepted member connection that later drops ends the loop
    /// (true) or permits a reconnect (false). Read only in member mode.
    public let clusterMemberStopsOnDisconnect: Bool
    /// Whether this member answers its cluster service supervisor's drain for the pair's coordinated update
    /// (`ClusterUpdateDrainRequest`). Only a coordinator-paired part does: the control-only member inside a
    /// local-API leader holds no pair slot, but its leader's HTTP server serves requests the member cannot see.
    public let clusterMemberAnswersUpdateDrain: Bool
    /// Cluster member only: the models whose pair-serving grant this Mac's
    /// rank has passed (`ClusterMemberPreparation.prepare`).
    /// A member serves no solo inference, so for these models the single-Mac
    /// requirements, which a pair is not judged by, do not keep them out of
    /// the member's registration and pair approval. Ignored in every other role.
    public let pairServingGrantedModelIDs: Set<String>
    /// Whether an APNs relay producer is running for this serve loop. Kept
    /// separate from host-service ownership so standard bundles without the
    /// optional `darkbloom-apns-relay` helper skip startup and late-token waits.
    public let apnsRelayAvailable: Bool
    /// Require the sovereign weight-loader policy at model admission.
    public let enforceSovereignWeightAdmission: Bool
    /// Catalog model IDs marked `metadata["local_only"] == true`, excluded from
    /// coordinator advertisement, network loading, switch, and Autopilot.
    public let localOnlyModelIDs: Set<String>

    public init(
        coordinatorURL: String,
        hardware: HardwareInfo,
        models: [ModelInfo],
        config: ProviderConfig,
        authToken: String? = nil,
        runtimeHashes: RuntimeHashes? = nil,
        runtimeCapabilities: Set<ProviderRuntimeCapability> = [],
        modelHashes: [String: String] = [:],
        modelHashFingerprints: [String: String] = [:],
        localEndpoint: LocalInferenceHTTPConfig? = nil,
        configPath: URL? = nil,
        autopilotInventory: [ModelInfo] = [],
        autopilotPendingCandidates: AutopilotStartInventory.Pending? = nil,
        executionRole: ProviderExecutionRole = .solo,
        clusterMemberStopsOnDisconnect: Bool = true,
        clusterMemberAnswersUpdateDrain: Bool = false,
        pairServingGrantedModelIDs: Set<String> = [],
        apnsRelayAvailable: Bool = false,
        enforceSovereignWeightAdmission: Bool = false,
        localOnlyModelIDs: Set<String> = []
    ) {
        self.coordinatorURL = coordinatorURL
        self.hardware = hardware
        self.models = models
        self.autopilotInventory = autopilotInventory
        self.autopilotPendingCandidates = autopilotPendingCandidates
        self.config = config
        self.configPath = configPath
        self.authToken = authToken
        self.runtimeHashes = runtimeHashes
        self.runtimeCapabilities = runtimeCapabilities
        self.modelHashes = modelHashes
        self.modelHashFingerprints = modelHashFingerprints
        self.localEndpoint = localEndpoint
        self.executionRole = executionRole
        self.clusterMemberStopsOnDisconnect = clusterMemberStopsOnDisconnect
        self.clusterMemberAnswersUpdateDrain = clusterMemberAnswersUpdateDrain
        self.pairServingGrantedModelIDs = pairServingGrantedModelIDs
        self.apnsRelayAvailable = apnsRelayAvailable
        self.enforceSovereignWeightAdmission = enforceSovereignWeightAdmission
        self.localOnlyModelIDs = localOnlyModelIDs
    }

    /// The owner's idle time where me first applies to this provider (`LocalSettings.meFirstIdle`), else nil. A
    /// provider loop always has a coordinator, so it applies with the local endpoint beside it, as `[local]` says
    /// (`config.local`; an absent section keeps the defaults).
    var meFirstIdle: Duration? {
        (config.local ?? LocalSettings()).meFirstIdle(local: false, localEndpoint: localEndpoint != nil)
    }

    /// Whether this configuration admits a model (`ProviderExecutionRole.admitsModel`).
    func admitsModel(_ modelID: String, modelType: String? = nil) -> Bool {
        executionRole.admitsModel(modelID, modelType: modelType,
            pairServingGrantedModelIDs: pairServingGrantedModelIDs,
            runtimeCapabilities: runtimeCapabilities,
            localOnlyModelIDs: localOnlyModelIDs)
    }
}

extension ProviderExecutionRole {
    /// Whether a provider in this role admits a model: local-only models are
    /// never admitted to coordinator serving; otherwise by the single-Mac
    /// requirements, or, for a cluster member only, by the pair-serving grant
    /// its rank passed for that model. A member's capabilities are its
    /// hardware's and `cache_policy_v1`
    /// (`DistributedServingEligibility.memberRegistrationCapabilities`), so its
    /// grant, not the single-Mac requirements, admits its pair model.
    func admitsModel(_ modelID: String, modelType: String? = nil,
                     pairServingGrantedModelIDs: Set<String>,
                     runtimeCapabilities: Set<ProviderRuntimeCapability>,
                     localOnlyModelIDs: Set<String> = []) -> Bool {
        guard !ModelRuntimeRequirements.isLocalOnly(
            modelID: modelID, modelType: modelType, localOnlyModelIDs: localOnlyModelIDs)
        else {
            return false
        }
        return (self == .clusterMember && pairServingGrantedModelIDs.contains(modelID))
            || ModelRuntimeRequirements.isEligible(
                modelID: modelID, modelType: modelType, available: runtimeCapabilities)
    }
}
