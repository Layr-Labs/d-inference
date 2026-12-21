// Copyright © 2026 Eigen Labs.
import Foundation
import Logging
import MLXLLM
import ProviderCoreFoundation
#if canImport(Darwin)
import Darwin
#endif

/// Where a native Qwen4 checkpoint keeps its n-gram (PLE) embedding table.
///
/// The SDK decides it once per model construction
/// (`Qwen4ExpPLEResidency.resolvedMode(forModelType:)`) from two process
/// switches: `DARKBLOOM_QWEN4_PLE_RESIDENCY` (`memory` or `ssd`), which wins,
/// then `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`: `1`, `true`, `yes` or `on` reads rows
/// from the checkpoint's shards on SSD for every Qwen4 type; `0`, `false`, `no`
/// or `off` keeps every row resident; unset, each type keeps its default
/// (`qwen4_moe`: memory, `qwen4_exp`: SSD). Release network serving pins
/// memory. When SSD offload is allowed, an operator's values win and the
/// LaunchAgent can forward them. A loaded model reports its residency (`reportLoaded`).
///
/// `[backend] qwen4_ngram_residency_by_model` in `provider.toml` (model ID →
/// `memory` | `ssd`) asks for a residency per qualified build. Because the
/// SDK reads one switch per process, the provider projects the map into that
/// switch before it scans or loads a model (`apply`), so the memory a model is
/// quoted (`Qwen4ExpMmapFootprint`, `Qwen4ExpLoadFootprint`) and the memory it
/// loads into agree. A map no single switch value can honour (one build on SSD,
/// another in memory against their defaults) is reported and leaves the switch
/// unset. A projected value is this process's, not the operator's: it is never
/// written into a service plist (`LaunchAgent.passthroughEnvironment`), and a
/// child `darkbloom` recognises it by `injectedMarkerKey` and projects its own
/// configuration again.
public enum Qwen4NgramResidency: String, Sendable, Equatable, CaseIterable {
    /// Every row is a resident weight.
    case memory
    /// Rows are read from the checkpoint's shards on SSD as each token needs them.
    case ssd

    /// The SDK's process switch.
    public static let environmentKey = Qwen4ExpPLEResidency.mmapFlag
    /// The SDK's named residency switch (`memory`/`resident` or `ssd`/`mmap`),
    /// which wins over `environmentKey` there
    /// (`Qwen4ExpPLEResidency.resolvedMode(forModelType:)`). The provider sets
    /// it to `memory` when SSD offload is disabled.
    public static let residencyEnvironmentKey = Qwen4ExpPLEResidency.residencyFlag
    /// Set beside a projected value, holding the same value; never forwarded.
    public static let injectedMarkerKey = "DARKBLOOM_QWEN4_NGRAM_RESIDENCY_INJECTED"

    private static let logger = Logger(label: "darkbloom.Qwen4NgramResidency")

    /// A configured value: `memory` or `ssd`, trimmed, in any case.
    public static func parse(_ raw: String) -> Qwen4NgramResidency? {
        Qwen4NgramResidency(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// The SDK's reading of the switch; nil leaves each type its default.
    static func switchValue(_ raw: String?) -> Qwen4NgramResidency? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on": .ssd
        case "0", "false", "no", "off": .memory
        default: nil
        }
    }

    /// The switch value that selects `residency` for every Qwen4 type.
    var switchValue: String {
        switch self {
        case .memory: "0"
        case .ssd: "1"
        }
    }

    /// A build's residency with the switch unset (the SDK's per-type default).
    public static func defaultResidency(for build: Qwen4ModelIdentity.Build) -> Qwen4NgramResidency {
        Qwen4ExpPLEResidency.residentByDefaultModelTypes.contains(build.modelType) ? .memory : .ssd
    }

    /// What `projection` decided for a configuration.
    public struct Projection: Equatable, Sendable {
        /// The switch value to set, or nil to leave the operator's value, or
        /// nothing, in place.
        public var value: String?
        /// The operator set the switch; the map was not consulted.
        public var operatorOverride = false
        /// Entries that name no qualified native Qwen4 build or no residency.
        public var ignored: [String] = []
        /// Why the map could not be honoured with one switch value.
        public var conflict: String?
    }

    /// Whether `environment`'s switch value is a projection (this process's
    /// or a parent `darkbloom`'s) rather than the operator's.
    public static func isInjected(
        in environment: [String: String], projectedHere: Bool = Qwen4NgramResidency.projectedHere
    ) -> Bool {
        guard let value = environment[environmentKey] else { return false }
        return projectedHere || environment[injectedMarkerKey] == value
    }

    /// The switch value that gives every listed build its configured residency
    /// and every other build its default; nil when the operator set the switch,
    /// when every build keeps its default, or when no single value can.
    public static func projection(
        byModel: [String: String], environment: [String: String],
        projectedHere: Bool = Qwen4NgramResidency.projectedHere,
        allowSSDOffload: Bool = !ServiceLaunchCheck.enforcedInThisBuild
    ) -> Projection {
        var result = Projection()
        var wanted: [Qwen4ModelIdentity.Build: Qwen4NgramResidency] = [:]
        var owners: [Qwen4ModelIdentity.Build: String] = [:]
        for (modelID, raw) in byModel.sorted(by: { $0.key < $1.key }) {
            guard let build = Qwen4ModelIdentity.build(for: modelID) else {
                result.ignored.append("\(modelID): not a qualified native Qwen4 model")
                continue
            }
            guard let residency = parse(raw) else {
                result.ignored.append("\(modelID) = \"\(raw)\": expected \"memory\" or \"ssd\"")
                continue
            }
            if !allowSSDOffload, residency == .ssd {
                result.ignored.append("\(modelID): SSD offload is disabled")
                continue
            }
            if let earlier = wanted[build], earlier != residency {
                result.conflict = "\(owners[build] ?? "") and \(modelID) name one model with different residencies"
                return result
            }
            wanted[build] = residency
            owners[build] = modelID
        }
        if !allowSSDOffload {
            result.value = Qwen4NgramResidency.memory.switchValue
            return result
        }
        if let named = environment[residencyEnvironmentKey],
            !named.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.operatorOverride = true
            return result
        }
        let operatorValue = environment[environmentKey].flatMap { $0.isEmpty ? nil : $0 }
        if operatorValue != nil, !isInjected(in: environment, projectedHere: projectedHere) {
            result.operatorOverride = true
            return result
        }
        let desired = Qwen4ModelIdentity.Build.allCases.map { wanted[$0] ?? defaultResidency(for: $0) }
        let defaults = Qwen4ModelIdentity.Build.allCases.map(defaultResidency(for:))
        guard desired != defaults else { return result }
        if let only = desired.first, desired.allSatisfy({ $0 == only }) {
            result.value = only.switchValue
        } else {
            let detail = Qwen4ModelIdentity.Build.allCases.indices.map { index in
                "\(Qwen4ModelIdentity.Build.allCases[index].modelType) \(desired[index].rawValue)"
            }.joined(separator: ", ")
            result.conflict = "one process switch cannot give \(detail)"
        }
        return result
    }

    /// Project `byModel` into this process's switch before a model is scanned
    /// or loaded. Idempotent; a projection inherited from a parent is
    /// recomputed from this configuration (and removed if it asks for none).
    @discardableResult
    public static func apply(
        byModel: [String: String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowSSDOffload: Bool = !ServiceLaunchCheck.enforcedInThisBuild
    ) -> Projection {
        let projection = projection(byModel: byModel, environment: environment, allowSSDOffload: allowSSDOffload)
        for entry in projection.ignored {
            logger.warning("qwen4_ngram_residency_by_model: ignoring \(entry)")
        }
        if !allowSSDOffload {
            enforceMemoryResidencyForNetworkServing(enforced: true)
            return projection
        }
        if let conflict = projection.conflict {
            logger.warning(
                "qwen4_ngram_residency_by_model: \(conflict); each Qwen4 model keeps its default. Set \(environmentKey) to choose one residency for every Qwen4 model.")
        }
        guard !projection.operatorOverride else { return projection }
        if let value = projection.value {
            setenv(environmentKey, value, 1)
            setenv(injectedMarkerKey, value, 1)
            state.projected = true
            logger.info("qwen4_ngram_residency_by_model: \(environmentKey)=\(value) for this process")
        } else if isInjected(in: environment) {
            unsetenv(environmentKey)
            unsetenv(injectedMarkerKey)
            state.projected = false
        }
        return projection
    }

    /// Pins every native Qwen4 n-gram table in memory for network serving in a
    /// build that enforces the serving gate (`enforced`): the named residency
    /// `memory`, the switch `0` and its marker, replacing any operator value,
    /// so the SDK, the scanner's quote and the serving scrub agree. A debug
    /// build leaves the environment as it is.
    public static func enforceMemoryResidencyForNetworkServing(enforced: Bool = ServiceLaunchCheck.enforcedInThisBuild) {
        guard enforced else { return }
        setenv(residencyEnvironmentKey, Self.memory.rawValue, 1)
        setenv(environmentKey, Self.memory.switchValue, 1)
        setenv(injectedMarkerKey, Self.memory.switchValue, 1)
        state.projected = true
    }

    /// Log the residency a loaded native Qwen4 model reports
    /// (`Qwen4ExpPLEResidencyReporting`) beside the one the scanner quoted its
    /// memory for (the SDK's resolution for `modelType` in this process). They
    /// agree unless the switches changed between the scan and the load.
    @discardableResult
    public static func reportLoaded(
        _ loaded: Qwen4ExpPLEResidencyMode, modelType: String?, modelID: String?
    ) -> Bool {
        let quoted = Qwen4ExpPLEResidency.resolvedMode(forModelType: modelType)
        let id = modelID ?? modelType ?? "qwen4"
        if loaded == quoted {
            logger.info("qwen4 n-gram table for \(id): \(loaded.rawValue) (as quoted)")
            return true
        }
        logger.warning(
            "qwen4 n-gram table for \(id): loaded \(loaded.rawValue) but its memory was quoted for \(quoted.rawValue)")
        return false
    }

    /// Whether this process set the switch itself.
    public static var projectedHere: Bool { state.projected }

    /// The keys this process set itself (not the operator's): never persisted.
    public static var injectedKeys: Set<String> { projectedHere ? [environmentKey] : [] }

    private static let state = State()

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var projected: Bool {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }
}
