// Copyright © 2026 Eigen Labs.
import Foundation
import ProviderAppAttest

/// The provider's switch forwarding activation matrix.
///
/// Every key the LaunchAgent can consider is probed with the production
/// `LaunchAgent.passthroughEnvironment` (an operator-set key is never a
/// release-injected default, so the probe passes an explicit empty injected
/// set), the production `ServingPerformanceProfiles.runtimeOverridesAreAbsent`
/// with an explicit empty injected set for the non-Qwen4 model-type scope
/// (`nil`) and for the Qwen4-35B-A3B model types, and the single-Mac
/// `LaunchAgent.makeServicePlist` mixed-prefill entry. The test suite asserts
/// every probe's installed-service environment equals the production
/// `LaunchAgent.makeServicePlist` environment for the same key and value when
/// the process carries no release-injected defaults. The result is read-only:
/// it never reads the installed plist, never calls `launchctl` and never
/// changes a process environment.
///
/// The matrix separates the two activation paths an operator has:
/// - A foreground process reads the raw operator environment directly, so any
///   key the shell exports reaches it (when the code reads that key).
/// - An installed service sees only what `makeServicePlist` writes into its
///   `EnvironmentVariables`: the allowlists, the reviewed Qwen4 restoring values,
///   the Qwen4 network-policy values, the single-Mac mixed-prefill entry and the
///   canonical memory policy.
///
/// Forwarding also does not prove a key is read by the pinned SDK or provider;
/// that depends on the key's reader. This enum records what the provider's
/// forwarding layer does with the key and value it is given.
public enum ProviderSwitchActivationMatrix {
    /// How a key's service forwarding behaved across its probes (`makeRow`).
    public enum Rule: String, Codable, Sendable, CaseIterable {
        /// Every non-empty probe value is persisted verbatim; empty is dropped.
        case verbatimNonEmpty
        /// Every probe value, including empty, is persisted verbatim.
        case verbatimIncludingEmpty
        /// Only the catalog's restoring values are persisted (`Qwen4KillSwitches`).
        case restoringOnly
        /// Only a reviewed subset of probe values is persisted.
        case selectedValues
        /// Every probe value is persisted in the parser's canonical spelling, not the raw input.
        case canonicalized
        /// Only the canonical single-Mac service plist forwards the key.
        case servicePlistOnly
        /// None of the probe values is persisted by either path.
        case neverForwarded
    }

    /// A catalog entry that classifies a key beyond raw forwarding.
    public struct Catalog: Codable, Sendable, Equatable {
        public let name: String
        public let restoringValues: [String]
        public let restoreDescription: String
        public let changesCapacity: Bool
        public let onByDefault: Bool
    }

    /// One probe of one key through one environment map.
    public struct Cell: Codable, Sendable, Equatable {
        public let input: String
        /// The value `LaunchAgent.passthroughEnvironment` returns.
        public let passthrough: String?
        /// The value the canonical single-Mac `LaunchAgent.makeServicePlist`
        /// writes for this operator-set key with no release-injected defaults.
        public let installedService: String?
        /// Whether a reviewed serving profile survives this environment entry
        /// for a model whose type is not a Qwen4-35B-A3B type (`modelType: nil`).
        public let keepsReviewedProfile: Bool
        /// Whether a reviewed serving profile survives for a Qwen4-35B-A3B model
        /// type (`qwen4_moe_text` / `qwen4_moe`). The production gate reads the
        /// reviewed stripe only for those types.
        public let keepsReviewedProfileForQwen4ModelTypes: Bool
        /// The foreground process sees the raw input while the service does not
        /// receive that same non-empty value (it is omitted or canonicalized).
        public var differsFromForeground: Bool {
            !input.isEmpty && installedService != input
        }
    }

    /// All facts the matrix knows about one environment key.
    public struct Row: Codable, Sendable, Equatable {
        public let key: String
        public let family: String
        public let sources: [String]
        public let inferenceAllowlisted: Bool
        public let serviceAllowlisted: Bool
        public let catalogs: [Catalog]
        public let rule: Rule
        public let cells: [Cell]
        public let serviceForwardedValues: [String]
        public let foregroundDivergentValues: [String]
        /// Probe values that drop a reviewed profile on either production model
        /// type scope (non-Qwen4 or Qwen4).
        public let profileDroppedValues: [String]
        /// Probe values that drop a reviewed profile for Qwen4-35B-A3B model types.
        public let profileDroppedValuesForQwen4ModelTypes: [String]
        /// Probe values whose reviewed-profile result depends on the model type.
        public let profileModelTypeDependentValues: [String]
        /// Whether `LaunchAgent.passthroughEnvironment` drops the key's value
        /// when it is marked injected by `SDKFeatureDefaults`.
        public let suppressedWhenInjected: Bool

        public var isForwardedToService: Bool { !serviceForwardedValues.isEmpty }
        public var hasForegroundDivergence: Bool { !foregroundDivergentValues.isEmpty }
    }

    public struct Summary: Codable, Sendable, Equatable {
        public let keys: Int
        public let forwardedKeys: Int
        public let neverForwardedKeys: Int
        public let verbatimNonEmpty: Int
        public let verbatimIncludingEmpty: Int
        public let restoringOnly: Int
        public let selectedValues: Int
        public let canonicalized: Int
        public let servicePlistOnly: Int
        public let keysDroppingReviewedProfile: Int
        public let keysWithModelTypeDependentProfile: Int
        public let keysWithForegroundDivergence: Int
        public let qwen4CatalogKeys: Int
        public let gemma4CatalogKeys: Int
    }

    /// One key from the current operator environment.
    public struct EnvironmentEntry: Codable, Sendable, Equatable {
        public let key: String
        public let currentValue: String
        public let serviceValue: String?
        public let keepsReviewedProfile: Bool
        public let keepsReviewedProfileForQwen4ModelTypes: Bool
        public let rule: Rule
        public let status: String
    }

    /// The values every key is probed with. Several are the spellings that
    /// discriminate exact, reviewed-only, restoring-only and canonical rules.
    public static let probeValues: [String] = [
        "", "0", "1", "2", "4", "5", "16", "64", "100", "150", "2048", "4096", "8192", "16384",
        "off", "on", "false", "true", " 0 ", " 1 ",
        "ultra", "trust", "memory", "ssd", "shadow", "free-only", "reclaimable",
        "gemma-4-26b-qat-4bit=1024", "garbage",
    ]

    static let canonicalSingleMacProgramArguments = [
        "/bin/darkbloom", "start", "--foreground", "--coordinator-url", "ws://127.0.0.1:1",
        "--model", "gemma-4-26b-qat-4bit",
    ]

    /// The production model types for which the reviewed stripe gate applies;
    /// both share `EngineV2Factory.qwen4DecodeStepsDefaultModelTypes`.
    static let qwen4ProfileModelTypes: [String] =
        EngineV2Factory.qwen4DecodeStepsDefaultModelTypes.sorted()

    static let specialKeys: Set<String> = [
        Qwen4NetworkPolicy.tiersKey,
        Qwen4NetworkPolicy.concurrencyKey,
        Qwen4NgramResidency.environmentKey,
        Qwen4NgramResidency.residencyEnvironmentKey,
        AppAttestWorkerSelection.qualificationEnvironment,
        SystemMemory.availabilityEnvironmentKey,
        MixedPrefillPolicy.modelKey,
        MixedPrefillPolicy.globalKey,
        GemmaOptimizationEnvironment.safeR1Key,
        CapacityHeartbeatThrottle.environmentKey,
        PrefixCachePolicy.statsIntervalEnvironmentFlag,
    ]

    /// Every key the matrix knows: both LaunchAgent allowlists, both reviewed
    /// switch catalogs and the special forwarding paths.
    public static func candidateKeys() -> [String] {
        var keys = Set(LaunchAgent.passthroughEnvKeys)
        keys.formUnion(Qwen4KillSwitches.all.map(\.key))
        keys.formUnion(Gemma4KillSwitches.all.map(\.key))
        keys.formUnion(specialKeys)
        return keys.sorted()
    }

    /// Probe one key with one operator value in isolation. A key the operator
    /// sets is never a release-injected default, so the probe passes an empty
    /// injected set to the production forwarding and profile-gate functions.
    public static func probe(key: String, value: String) -> Cell {
        let environment = [key: value]
        let passthrough = LaunchAgent.passthroughEnvironment(
            from: environment, injected: [], qwen4ResidencyProjected: false)[key]
        let installed = installedServiceEnvironment(environment)[key]
        return Cell(
            input: value,
            passthrough: passthrough,
            installedService: installed,
            keepsReviewedProfile: keepsReviewedProfile(environment),
            keepsReviewedProfileForQwen4ModelTypes: keepsReviewedProfileForQwen4ModelTypes(environment)
        )
    }

    static func keepsReviewedProfile(_ environment: [String: String]) -> Bool {
        ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            environment, modelType: nil, injected: [])
    }

    static func keepsReviewedProfileForQwen4ModelTypes(_ environment: [String: String]) -> Bool {
        !qwen4ProfileModelTypes.isEmpty && qwen4ProfileModelTypes.allSatisfy { modelType in
            ServingPerformanceProfiles.runtimeOverridesAreAbsent(
                environment, modelType: modelType, injected: [])
        }
    }

    /// The environment map the single-Mac `darkbloom start` service plist writes
    /// for an operator environment carrying no release-injected defaults:
    /// `passthroughEnvironment` with an explicit empty injected set plus the
    /// single-Mac mixed-prefill entry read from the production builder. The test
    /// suite asserts equality with `productionServicePlistEnvironment` for every
    /// key and probe value.
    static func installedServiceEnvironment(_ environment: [String: String]) -> [String: String] {
        var out = LaunchAgent.passthroughEnvironment(
            from: environment, injected: [], qwen4ResidencyProjected: false)
        let key = MixedPrefillPolicy.modelKey
        if environment[key] != nil,
           let entry = productionServicePlistEnvironment(environment)[key] {
            out[key] = entry
        }
        return out
    }

    /// The actual single-Mac `LaunchAgent.makeServicePlist` environment, using
    /// the calling process's injected-key set as `darkbloom start` does.
    static func productionServicePlistEnvironment(_ environment: [String: String]) -> [String: String] {
        let plist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label,
            programArguments: canonicalSingleMacProgramArguments,
            logPath: "/tmp/darkbloom-switch-activation-matrix.log",
            environment: environment
        )
        return plist["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    public static func row(for key: String) -> Row? {
        guard candidateKeys().contains(key) else { return nil }
        return makeRow(for: key)
    }

    public static func rows() -> [Row] {
        candidateKeys().map(makeRow(for:))
    }

    static func makeRow(for key: String) -> Row {
        let qwen4 = Qwen4KillSwitches.byKey[key]
        let gemma4 = Gemma4KillSwitches.byKey[key]
        var catalogs: [Catalog] = []
        if let qwen4 {
            catalogs.append(Catalog(
                name: "Qwen4KillSwitches",
                restoringValues: qwen4.restoringValues,
                restoreDescription: describe(qwen4.restore),
                changesCapacity: qwen4.changesCapacity,
                onByDefault: qwen4.onByDefault
            ))
        }
        if let gemma4 {
            catalogs.append(Catalog(
                name: "Gemma4KillSwitches",
                restoringValues: gemma4.restoringValues,
                restoreDescription: describe(gemma4.restore),
                changesCapacity: gemma4.changesCapacity,
                onByDefault: gemma4.onByDefault
            ))
        }
        // A shipping-profile key is also probed at its installed value and its
        // rollback, which the shared spellings need not include.
        var values = probeValues
        if let setting = SDKFeatureDefaults.shippingSettings[key] {
            for value in [setting.value, setting.rollback] where !values.contains(value) { values.append(value) }
        }
        // So is a key that forwards exact values only, at each of them.
        if case .exactValues(let accepted)? = LaunchAgentForwardingRegistry.sweepRules[key]
            ?? LaunchAgentForwardingRegistry.shippingProfileRules[key] {
            for value in accepted.sorted() where !values.contains(value) { values.append(value) }
        }
        let cells = values.map { probe(key: key, value: $0) }
        let forwardingRule = classify(
            cells: cells, qwen4: qwen4, gemma4: gemma4)
        let forwarded = cells.filter { $0.installedService != nil }.map(\.input)
        let divergent = cells.filter(\.differsFromForeground).map(\.input)
        let dropped = cells.filter {
            !$0.keepsReviewedProfile || !$0.keepsReviewedProfileForQwen4ModelTypes
        }.map(\.input)
        let droppedQwen4 = cells.filter { !$0.keepsReviewedProfileForQwen4ModelTypes }.map(\.input)
        let modelTypeDependent = cells.filter {
            $0.keepsReviewedProfile != $0.keepsReviewedProfileForQwen4ModelTypes
        }.map(\.input)
        let sample = cells.first { !$0.input.isEmpty && $0.installedService != nil }?.input
            ?? qwen4?.restoringValue ?? gemma4?.restoringValue ?? "1"
        let base = LaunchAgent.passthroughEnvironment(
            from: [key: sample], injected: [], qwen4ResidencyProjected: false)[key]
        let injected = LaunchAgent.passthroughEnvironment(
            from: [key: sample], injected: [key], qwen4ResidencyProjected: false)[key]
        let suppressed = base != nil && injected == nil
        let inference = LaunchAgent.inferencePassthroughEnvKeys.contains(key)
        let service = LaunchAgent.passthroughEnvKeys.contains(key)
        var sources: [String] = []
        if inference {
            sources.append("LaunchAgent.inferencePassthroughEnvKeys")
        } else if service {
            sources.append("LaunchAgent.passthroughEnvKeys")
        }
        if qwen4 != nil { sources.append("Qwen4KillSwitches") }
        if gemma4 != nil { sources.append("Gemma4KillSwitches") }
        if specialKeys.contains(key) { sources.append("special") }
        if sources.isEmpty { sources.append("probed") }
        return Row(
            key: key,
            family: family(of: key),
            sources: sources,
            inferenceAllowlisted: inference,
            serviceAllowlisted: service,
            catalogs: catalogs,
            rule: forwardingRule,
            cells: cells,
            serviceForwardedValues: forwarded,
            foregroundDivergentValues: divergent,
            profileDroppedValues: dropped,
            profileDroppedValuesForQwen4ModelTypes: droppedQwen4,
            profileModelTypeDependentValues: modelTypeDependent,
            suppressedWhenInjected: suppressed
        )
    }

    static func classify(
        cells: [Cell],
        qwen4: Qwen4KillSwitches.Switch?,
        gemma4: Gemma4KillSwitches.Switch?
    ) -> Rule {
        guard cells.contains(where: { $0.installedService != nil }) else {
            return .neverForwarded
        }
        if cells.allSatisfy({ $0.installedService != nil }),
           cells.contains(where: { $0.installedService != $0.input }) {
            return .canonicalized
        }
        if cells.allSatisfy({ $0.installedService == $0.input }) {
            return .verbatimIncludingEmpty
        }
        if cells.allSatisfy({ cell in
            cell.input.isEmpty ? cell.installedService == nil : cell.installedService == cell.input
        }) {
            return .verbatimNonEmpty
        }
        if let qwen4, cells.contains(where: { $0.installedService != nil }),
           cells.allSatisfy({ $0.installedService == nil || qwen4.restores($0.input) }) {
            return .restoringOnly
        }
        if let gemma4, cells.contains(where: { $0.installedService != nil }),
           cells.allSatisfy({ $0.installedService == nil || gemma4.restores($0.input) }) {
            return .restoringOnly
        }
        if cells.contains(where: { $0.passthrough == nil && $0.installedService != nil }) {
            return .servicePlistOnly
        }
        return .selectedValues
    }

    static func describe(_ restore: Qwen4KillSwitches.Restore) -> String {
        switch restore {
        case .zero: "exactly 0"
        case .offWord: "off word (0, false, no, off)"
        case .onWord: "on word (1, true, yes, on)"
        case .exactly(let value): "exactly \(value)"
        case .oneOf(let values): "one of \(values.joined(separator: ", "))"
        }
    }

    static func describe(_ restore: Gemma4KillSwitches.Restore) -> String {
        switch restore {
        case .zero: "exactly 0"
        case .offWord: "off word (0, false, no, off)"
        case .exactly(let value): "exactly \(value)"
        case .oneOf(let values): "one of \(values.map { $0.isEmpty ? "(empty)" : $0 }.joined(separator: ", "))"
        }
    }

    static func family(of key: String) -> String {
        if key.hasPrefix("DARKBLOOM_QWEN4_") { return "qwen4" }
        if key.hasPrefix("DARKBLOOM_GEMMA4_") { return "gemma4" }
        if key.hasPrefix("DARKBLOOM_GEMMA_") { return "gemma" }
        if key.hasPrefix("DARKBLOOM_CBV2_") { return "cbv2" }
        if key.hasPrefix("DARKBLOOM_PREFIX_") { return "prefix-cache" }
        if key.hasPrefix("DARKBLOOM_MIMO_") { return "mimo" }
        if key.hasPrefix("DARKBLOOM_INKLING") { return "inkling" }
        if key.hasPrefix("DARKBLOOM_CLUSTER_") { return "cluster" }
        if key.hasPrefix("DARKBLOOM_QWEN") { return "qwen" }
        if key.hasPrefix("MLX_") { return "mlx" }
        return "provider"
    }

    public static func summary(_ rows: [Row]) -> Summary {
        func count(_ rule: Rule) -> Int { rows.filter { $0.rule == rule }.count }
        return Summary(
            keys: rows.count,
            forwardedKeys: rows.filter(\.isForwardedToService).count,
            neverForwardedKeys: count(.neverForwarded),
            verbatimNonEmpty: count(.verbatimNonEmpty),
            verbatimIncludingEmpty: count(.verbatimIncludingEmpty),
            restoringOnly: count(.restoringOnly),
            selectedValues: count(.selectedValues),
            canonicalized: count(.canonicalized),
            servicePlistOnly: count(.servicePlistOnly),
            keysDroppingReviewedProfile: rows.filter { !$0.profileDroppedValues.isEmpty }.count,
            keysWithModelTypeDependentProfile: rows.filter {
                !$0.profileModelTypeDependentValues.isEmpty
            }.count,
            keysWithForegroundDivergence: rows.filter(\.hasForegroundDivergence).count,
            qwen4CatalogKeys: rows.filter { $0.catalogs.contains { $0.name == "Qwen4KillSwitches" } }.count,
            gemma4CatalogKeys: rows.filter { $0.catalogs.contains { $0.name == "Gemma4KillSwitches" } }.count
        )
    }

    /// Matrix entries for operator keys set in `environment`. Keys that a
    /// release or parent injected (`SDKFeatureDefaults`) or that the provider
    /// projected from `provider.toml` (`Qwen4NgramResidency`) are omitted: they
    /// are not operator switches.
    public static func currentEnvironment(_ environment: [String: String]) -> [EnvironmentEntry] {
        let known = Set(candidateKeys())
        let installed = productionServicePlistEnvironment(environment)
        let rules = Dictionary(uniqueKeysWithValues: rows().map { ($0.key, $0.rule) })
        return environment.keys.filter { key in
            known.contains(key)
                && !SDKFeatureDefaults.isInjected(key, in: environment)
                && !(key == Qwen4NgramResidency.environmentKey
                    && Qwen4NgramResidency.isInjected(in: environment))
        }.sorted().map { key in
            let value = environment[key] ?? ""
            let serviceValue = installed[key]
            let status: String
            if let serviceValue, serviceValue == value {
                status = "forwarded"
            } else if serviceValue != nil {
                status = "canonicalized"
            } else if value.isEmpty {
                status = "empty-dropped"
            } else {
                status = "foreground-only"
            }
            let single = [key: value]
            return EnvironmentEntry(
                key: key,
                currentValue: value,
                serviceValue: serviceValue,
                keepsReviewedProfile: keepsReviewedProfile(single),
                keepsReviewedProfileForQwen4ModelTypes: keepsReviewedProfileForQwen4ModelTypes(single),
                rule: rules[key] ?? .neverForwarded,
                status: status
            )
        }
    }

    static func tableToken(_ value: String) -> String {
        value.isEmpty ? "(empty)" : value.replacingOccurrences(of: "|", with: "\\|")
    }

    static func list(_ values: [String]) -> String {
        values.isEmpty ? "-" : values.map { "\"\(tableToken($0))\"" }.joined(separator: ", ")
    }

    public static func markdown(_ rows: [Row] = ProviderSwitchActivationMatrix.rows()) -> String {
        var lines = [
            "| Key | Family | Rule | Restoring values | Service-forwarded probes "
                + "| Foreground-divergent probes | Profile-dropped probes "
                + "| Profile model-type-dependent probes | Catalogs |",
            "|---|---|---|---|---|---|---|---|---|",
        ]
        for row in rows {
            let restoring = row.catalogs.flatMap(\.restoringValues)
            let catalogNames = row.catalogs.map(\.name).joined(separator: ", ")
            lines.append("| `\(row.key)` | \(row.family) | \(row.rule.rawValue) | "
                + "\(list(restoring)) | \(list(row.serviceForwardedValues)) | "
                + "\(list(row.foregroundDivergentValues)) | \(list(row.profileDroppedValues)) | "
                + "\(list(row.profileModelTypeDependentValues)) | "
                + "\(catalogNames.isEmpty ? "-" : catalogNames) |")
        }
        return lines.joined(separator: "\n")
    }

    public static func textTable(_ rows: [Row] = ProviderSwitchActivationMatrix.rows()) -> String {
        var lines = [
            "KEY\tFAMILY\tRULE\tRESTORING\tSERVICE_FORWARDED\tFOREGROUND_DIVERGENT"
                + "\tPROFILE_DROPPED\tPROFILE_MODEL_TYPE_DEPENDENT\tSUPPRESSED_INJECTED\tCATALOGS",
        ]
        func tokens(_ values: [String]) -> String {
            values.isEmpty ? "-" : values.map(tableToken).joined(separator: ",")
        }
        for row in rows {
            let restoring = row.catalogs.flatMap(\.restoringValues)
            let catalogNames = row.catalogs.map(\.name).joined(separator: ",")
            lines.append([
                row.key,
                row.family,
                row.rule.rawValue,
                tokens(restoring),
                tokens(row.serviceForwardedValues),
                tokens(row.foregroundDivergentValues),
                tokens(row.profileDroppedValues),
                tokens(row.profileModelTypeDependentValues),
                row.suppressedWhenInjected ? "yes" : "no",
                catalogNames.isEmpty ? "-" : catalogNames,
            ].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }

    public static func summaryLines(_ summary: Summary) -> [String] {
        [
            "Switches: \(summary.keys)",
            "Forwarded to installed service: \(summary.forwardedKeys); never forwarded: \(summary.neverForwardedKeys)",
            "Rules: verbatimNonEmpty=\(summary.verbatimNonEmpty) "
                + "verbatimIncludingEmpty=\(summary.verbatimIncludingEmpty) "
                + "restoringOnly=\(summary.restoringOnly) selectedValues=\(summary.selectedValues) "
                + "canonicalized=\(summary.canonicalized) servicePlistOnly=\(summary.servicePlistOnly)",
            "Drops reviewed profile at some value: \(summary.keysDroppingReviewedProfile) "
                + "(model-type-dependent: \(summary.keysWithModelTypeDependentProfile)); "
                + "foreground-divergent at some value: \(summary.keysWithForegroundDivergence)",
            "Catalog entries: Qwen4KillSwitches=\(summary.qwen4CatalogKeys) "
                + "Gemma4KillSwitches=\(summary.gemma4CatalogKeys)",
        ]
    }

    public static func textTable(_ entries: [EnvironmentEntry]) -> String {
        var lines = [
            "KEY\tCURRENT\tSERVICE\tPROFILE\tPROFILE_QWEN4\tRULE\tSTATUS",
        ]
        for entry in entries {
            lines.append([
                entry.key,
                tableToken(entry.currentValue),
                entry.serviceValue.map(tableToken) ?? "-",
                entry.keepsReviewedProfile ? "kept" : "dropped",
                entry.keepsReviewedProfileForQwen4ModelTypes ? "kept" : "dropped",
                entry.rule.rawValue,
                entry.status,
            ].joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }
}
