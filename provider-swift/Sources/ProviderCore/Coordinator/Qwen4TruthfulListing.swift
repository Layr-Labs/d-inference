// Copyright © 2026 Eigen Labs.

import Foundation
import Logging

/// `DARKBLOOM_QWEN4_TRUTHFUL_LISTING` (OPEN #13b): a Mac advertises
/// Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`) to the coordinator only when
/// it can load it.
///
/// The decision is made at every registration, connect and reconnect alike,
/// against the free-for-load the heartbeat reports
/// (`BackendCapacity.freeForLoadGb`). That figure is the weight GB loadable
/// now, net of the activation and minimum-KV load headroom, with idle
/// resident models credited as reclaimable.
/// - A model loaded on this Mac is always advertised.
/// - A cold one is advertised only if its quote (`estimatedMemoryGb`, in the
///   n-gram residency its slot would use) fits that figure.
///
/// A Mac that lists Qwen4 but can never load it answers every request routed
/// to it with a capacity 503: lost latency, and a capacity strike each time.
/// The scanner's own filter (quote against the Mac's available memory) lets a
/// 64 GB Mac list Qwen4 although the load gate needs the quote plus ~6.5 GB
/// of headroom under the cap.
///
/// Every other model is advertised as before. The decision is logged on
/// stderr (`logger`), so a serve log shows it with its figures.
///
/// On by default; `0`, `false`, `no` or `off` (trimmed, any case) advertises
/// Qwen4 as before. Read once per process; the LaunchAgent forwards it.
enum Qwen4TruthfulListing {
    static let environmentKey = "DARKBLOOM_QWEN4_TRUTHFUL_LISTING"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    /// The served Qwen4-35B-A3B and its text config. Flash-Next (`qwen4_exp`)
    /// and every other type are advertised as before.
    static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]

    /// The serve log's copy of each decision (stderr).
    static let logger = Logging.Logger(label: "darkbloom.Qwen4TruthfulListing")

    /// The serve log's copy of the startup preload's lines: a model it skipped
    /// for memory ("needs X GB, Y GB free"), one it loaded, one whose load
    /// failed. They otherwise go only to the unified log, where an info line is
    /// private and not kept, so a serve log could not say why a model didn't
    /// load. Same switch; the lines carry model IDs and memory figures only.
    static let preloadLogger = Logging.Logger(label: "darkbloom.StartupPreload")

    static func mirrorPreloadLine(_ line: String) {
        guard enabled else { return }
        preloadLogger.info("\(line)")
    }

    struct Decision: Equatable, Sendable {
        let modelID: String
        let advertised: Bool
        let line: String
    }

    static func gates(_ model: ModelInfo) -> Bool {
        model.modelType.map { modelTypes.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            ?? false
    }

    /// The decision for one Qwen4 model (nil for any other model, or with the
    /// switch off): `freeForLoadGb` is the weight GB loadable now, net of
    /// `loadHeadroomGb`; nil before the first memory sample, when the model
    /// is advertised as before.
    static func decide(_ model: ModelInfo, loaded: Bool, freeForLoadGb: Double?, loadHeadroomGb: Double?,
                       enabled: Bool = enabled) -> Decision? {
        guard enabled, gates(model) else { return nil }
        func gb(_ value: Double) -> String { String(format: "%.1f", value) }
        let headroom = loadHeadroomGb.map { " beside \(gb($0)) GB of load headroom" } ?? ""
        if loaded {
            return Decision(modelID: model.id, advertised: true,
                            line: "qwen4 listing: \(model.id) advertised: loaded on this Mac")
        }
        guard let free = freeForLoadGb, free.isFinite else {
            return Decision(modelID: model.id, advertised: true,
                            line: "qwen4 listing: \(model.id) advertised: no memory sample yet")
        }
        let quote = model.estimatedMemoryGb
        if quote <= free {
            return Decision(modelID: model.id, advertised: true,
                line: "qwen4 listing: \(model.id) advertised: it needs \(gb(quote)) GB of weights\(headroom); "
                    + "this Mac can load \(gb(free)) GB now")
        }
        return Decision(modelID: model.id, advertised: false,
            line: "qwen4 listing: \(model.id) NOT advertised on this connection: it needs \(gb(quote)) GB of "
                + "weights\(headroom); this Mac can load \(gb(free)) GB now (free-for-load, idle models credited). "
                + "\(environmentKey)=0 advertises it anyway")
    }

    /// `models` as this Mac can serve them now, and the Qwen4 decisions taken.
    static func filter(_ models: [ModelInfo], capacity: BackendCapacity?, enabled: Bool = enabled)
        -> (models: [ModelInfo], decisions: [Decision])
    {
        let loaded = Set(capacity?.slots.map(\.model) ?? [])
        var kept: [ModelInfo] = []
        var decisions: [Decision] = []
        for model in models {
            guard let decision = decide(model, loaded: loaded.contains(model.id),
                                        freeForLoadGb: capacity?.freeForLoadGb,
                                        loadHeadroomGb: capacity?.loadHeadroomGb, enabled: enabled) else {
                kept.append(model)
                continue
            }
            decisions.append(decision)
            if decision.advertised { kept.append(model) }
        }
        return (kept, decisions)
    }
}

extension CoordinatorClient {
    /// The models a registration carries: the advertised set, less a Qwen4
    /// build this Mac can't load now (`Qwen4TruthfulListing`, decided against
    /// the latest heartbeat capacity and logged on stderr).
    func registrationModels() -> [ModelInfo] {
        let listing = Qwen4TruthfulListing.filter(advertisedModelStore.models, capacity: state.backendCapacity)
        for decision in listing.decisions {
            Qwen4TruthfulListing.logger.info("\(decision.line)")
        }
        return listing.models
    }
}
