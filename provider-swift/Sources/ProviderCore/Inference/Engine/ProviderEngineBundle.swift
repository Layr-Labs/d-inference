import Foundation
import MLXLLM
import MLXLMCommon
import MLXNN

/// Read-only provider view of MTP activation and cumulative engine metrics.
/// It deliberately contains no model, prompt, token-id, or controller state.
public struct ProviderMTPStatusSnapshot: Sendable, Equatable {
    public let configured: Bool
    public let active: Bool
    public let verificationMode: String?
    /// `CBv2MTPAcceptance.name` of the installed rule (`exact` / `typical`).
    public let acceptance: String?
    public let rectangularVerificationRounds: Int
    public let serialVerificationRounds: Int
    public let fallbackReason: MTPFallbackReason?
    public let assistantSource: SpecDecArtifactSource?
    public let assistantRevision: String?
    public let assistantSourceRevision: String?
    public let assistantArtifactBytes: UInt64
    public let assistantResidentBytes: UInt64
    public let selectedDepth: Int
    public let decodeRowBucket: Int
    public let rounds: Int
    public let seedRows: Int
    public let proposedTokens: Int
    public let acceptedDraftTokens: Int
    public let committedEmittedTokens: Int
    /// Tokens the plain loop emitted while the drafter was attached: prefill
    /// first tokens, seed steps and depth-zero decode
    /// (`CBv2MTPMetrics.plainEmittedTokens`). The SDK counts them only under
    /// `DARKBLOOM_CBV2_MTP_ACCOUNTING`, so this is nil without it, and for a
    /// cluster pair, which reports no plain count.
    public let plainEmittedTokens: Int?
    public let acceptanceByPosition: [Int]
    public let skippedRows: [String: Int]
    public let controllerFallbacks: [String: Int]
    /// Verify windows folded into the drafter's head ahead of their round
    /// (`CBv2MTPMetrics.prefoldWindows`): the fast path, not a fallback.
    public let prefoldWindows: Int
    /// Planned decode steps by final draft depth, depth zero included; monotonic
    /// (`CBv2MTPMetrics.plannedDepthSteps`).
    public let plannedDepthSteps: [Int: Int]
    /// Request-probe mode's completed probe windows by outcome: `won`, `lost`, `measuring`.
    public let probeOutcomes: [String: Int]

    /// `DARKBLOOM_CBV2_MTP_ACCOUNTING` as the SDK's round driver reads it
    /// (`CBv2MTPRoundDriver.envEmittedAccounting`): once per process.
    static let plainEmissionsCounted = countsPlainEmissions(ProcessInfo.processInfo.environment)

    static func countsPlainEmissions(_ environment: [String: String]) -> Bool {
        guard let raw = environment["DARKBLOOM_CBV2_MTP_ACCOUNTING"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return ["1", "true", "yes", "on"].contains(raw)
    }

    init(
        status: MTPActivationStatus, metrics: CBv2MTPMetrics?,
        plainEmissionsCounted: Bool = Self.plainEmissionsCounted
    ) {
        let engineActive = metrics?.active == true
        // "Enabled but inert": drafter resident, engine reporting itself
        // active, zero rounds executed, and every planned row skipped as
        // kv_unsupported. `rounds` counts only rounds that DRAFTED and
        // VERIFIED, and the skip is recorded per scheduled row, so this can
        // only become true after real traffic has been planned and refused —
        // never on a freshly built engine. That matters: the post-build MTP
        // teardown gate (ProviderLoop+ModelLoading, +EngineV2Liveness,
        // StandaloneServer) reads `active` on a zero-traffic engine, where
        // rounds == 0 and the skip count is 0, so it cannot mis-fire there.
        let inertKVUnsupported =
            status.active && engineActive
            && (metrics?.rounds ?? 0) == 0
            && (metrics?.skippedRows["kv_unsupported"] ?? 0) > 0
        self.configured = status.configured
        // A slot executing zero rounds is NOT active. Reporting it active is
        // exactly what hid this state: it also made `mtp_active` lie to the
        // routing correction it exists for — an inert slot does not inflate
        // observed_decode_tps, so discounting its throughput is wrong in the
        // opposite direction.
        self.active = status.active && engineActive && !inertKVUnsupported
        self.verificationMode = metrics?.verificationMode.rawValue
        self.acceptance = metrics?.acceptance.name
        self.rectangularVerificationRounds = metrics?.rectangularVerificationRounds ?? 0
        self.serialVerificationRounds = metrics?.serialVerificationRounds ?? 0
        // Precedence: engine-says-off outranks engine-says-on-but-idle; the
        // two are mutually exclusive by construction. A load-time reason
        // (`status.reason`) still wins when the assistant never activated.
        if status.active && !engineActive {
            self.fallbackReason = .engineInactive
        } else if inertKVUnsupported {
            self.fallbackReason = .inertKVUnsupported
        } else {
            self.fallbackReason = status.reason
        }
        self.assistantSource = status.source
        self.assistantRevision = status.revision
        self.assistantSourceRevision = status.sourceRevision
        self.assistantArtifactBytes = status.artifactBytes
        self.assistantResidentBytes = status.assistantBytes
        self.selectedDepth = metrics?.selectedDepth ?? 0
        self.decodeRowBucket = metrics?.decodeRowBucket ?? 0
        self.rounds = metrics?.rounds ?? 0
        self.seedRows = metrics?.seedSteps ?? 0
        self.proposedTokens = metrics?.proposedTokens ?? 0
        self.acceptedDraftTokens = metrics?.acceptedTokens ?? 0
        self.committedEmittedTokens = metrics?.emittedTokens ?? 0
        self.plainEmittedTokens = plainEmissionsCounted ? metrics?.plainEmittedTokens : nil
        self.acceptanceByPosition = metrics?.perPositionAccepted ?? []
        self.skippedRows = metrics?.skippedRows ?? [:]
        self.controllerFallbacks = metrics?.controllerFallbacks ?? [:]
        self.prefoldWindows = metrics?.prefoldWindows ?? 0
        self.plannedDepthSteps = metrics?.plannedDepthSteps ?? [:]
        self.probeOutcomes = metrics?.probeOutcomes ?? [:]
    }

    /// `depth=steps` pairs in depth order, e.g. `0=812,1=40,2=16`; empty when no step was planned.
    var plannedDepthStepsText: String {
        plannedDepthSteps.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }
}

/// Opaque slot-owned assistant lifetime handle. The concrete owner is the
/// loaded `Gemma4AssistantDraftModel`; the adapter is what `EngineV2` calls.
final class ProviderMTPAssistantHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var owner: AnyObject?
    private var storedDrafter: (any CBv2MTPDrafter)?
    private var sourceTargetID: ObjectIdentifier?
    private var servingTarget: (any LanguageModel)?

    var drafter: (any CBv2MTPDrafter)? { lock.withLock { storedDrafter } }

    init(owner: AnyObject, drafter: any CBv2MTPDrafter) {
        self.owner = owner
        self.storedDrafter = drafter
    }

    func bind(sourceTarget: any LanguageModel, servingTarget: any LanguageModel) {
        lock.withLock {
            sourceTargetID = ObjectIdentifier(sourceTarget)
            self.servingTarget = servingTarget
        }
    }

    func recoveryServingTarget(for sourceTarget: any LanguageModel) -> (any LanguageModel)? {
        lock.withLock {
            guard owner != nil, storedDrafter != nil,
                sourceTargetID == ObjectIdentifier(sourceTarget)
            else { return nil }
            return servingTarget
        }
    }

    /// An assistant that holds its own token tables must agree with the target's.
    /// - Tables the owner or drafter states (`CBv2MTPAssistantTokenTableProviding`, such as
    ///   the Inkling 2 DSpark drafter's `markov_w1`, looked up with the target's sampled token
    ///   and then with drafts) need a row for every id the target samples, and drafts must be
    ///   ids the target samples.
    /// - A module owner's tables need a row for every id the target admits and a head no
    ///   wider than the target's. A module that holds none uses the target's tables.
    /// - An owner that is not a module and states nothing is refused: nothing shows which
    ///   tables it indexes.
    func requireTokenTables(fitting target: any LanguageModel) throws {
        let (owner, drafter) = lock.withLock { (owner, storedDrafter) }
        let mismatch = ProviderMTPAssistantLoadError.bindFailed(
            "the assistant's token tables do not match the target's")
        let targetTables = CBv2TokenTables.of(target)
        let holders: [AnyObject?] = [owner, drafter]
        let stated = holders.compactMap {
            ($0 as? any CBv2MTPAssistantTokenTableProviding)?.cbv2AssistantTokenTables
        }
        for tables in stated {
            guard let width = targetTables?.logitsWidth, tables.assistantFits(targetLogitsWidth: width)
            else { throw mismatch }
        }
        guard let module = owner as? Module else {
            guard !stated.isEmpty else {
                throw ProviderMTPAssistantLoadError.bindFailed("the assistant states no token tables")
            }
            return
        }
        guard let tables = CBv2TokenTables.of(module) else { return }
        guard let targetTables, let targetRows = targetTables.rowCount, let rows = tables.rowCount,
            rows >= targetRows, tables.logitsWidth > 0,
            tables.logitsWidth <= min(targetRows, targetTables.logitsWidth)
        else { throw mismatch }
    }

    func release() {
        lock.withLock {
            storedDrafter = nil
            servingTarget = nil
            sourceTargetID = nil
            owner = nil
        }
    }
}

/// One slot's engine and auxiliary ownership. `releaseAssistant()` is explicit
/// so teardown order is observable and cannot depend on struct temporary scope.
final class ProviderEngineBundle: @unchecked Sendable {
    /// Stable diagnostic identity; unlike an address it cannot be reused after a rebuild.
    let instanceID = UUID()
    let bridge: EngineV2Bridge
    let mtpArtifact: SpecDecArtifact?
    let mtpStatus: MTPActivationStatus
    let assistantBytes: UInt64
    /// GLM step setup charged per step beside request reservations; 0 elsewhere.
    let glm5NextStepSetupBytes: Int

    private let lock = NSLock()
    private var assistant: ProviderMTPAssistantHandle?
    private var pinnedAssistant: (any AnyObject & Sendable)?

    init(
        bridge: EngineV2Bridge,
        assistant: ProviderMTPAssistantHandle?,
        assistantBytes: UInt64,
        mtpArtifact: SpecDecArtifact?,
        mtpStatus: MTPActivationStatus,
        pinnedAssistant: (any AnyObject & Sendable)? = nil,
        glm5NextStepSetupBytes: Int = 0
    ) {
        self.bridge = bridge
        self.glm5NextStepSetupBytes = glm5NextStepSetupBytes
        self.assistant = assistant
        self.assistantBytes = assistantBytes
        self.mtpArtifact = mtpArtifact
        self.mtpStatus = mtpStatus
        self.pinnedAssistant = pinnedAssistant
    }

    convenience init(targetOnly bridge: EngineV2Bridge) {
        self.init(
            bridge: bridge, assistant: nil, assistantBytes: 0, mtpArtifact: nil,
            mtpStatus: .disabled(.configDisabled, configured: false))
    }

    var hasAssistant: Bool {
        lock.withLock { assistant != nil || pinnedAssistant != nil }
    }

    /// Move the slot-owned assistant into a liveness rebuild. The old bundle
    /// must not release a handle that the replacement engine is reusing.
    func takeAssistantForRecovery() -> ProviderMTPAssistantHandle? {
        lock.withLock {
            let current = assistant
            assistant = nil
            return current
        }
    }

    func releaseAssistant() {
        let handle = lock.withLock { () -> ProviderMTPAssistantHandle? in
            let current = assistant
            assistant = nil
            pinnedAssistant = nil
            return current
        }
        handle?.release()
    }

    deinit {
        releaseAssistant()
    }
}
