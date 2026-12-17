// Copyright © 2026 Eigen Labs.
import Foundation

/// One versioned, read-only schema for the switches declared by the three
/// reviewed provider registries: `Qwen4KillSwitches.all`,
/// `Gemma4KillSwitches.all` and `BetaFeatures.all` (`provider.toml` beta
/// toggles).
///
/// Scope is exactly those three registries. LaunchAgent passthrough allowlist
/// entries that are not listed there (for example `DARKBLOOM_PREFIX_CACHE` or
/// `DARKBLOOM_CBV2_MTP`), `Gemma4KillSwitches.ignoredServingProfileKeys`
/// (`DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL`) and beta environment alternatives
/// are outside this schema. It adds no switch, changes no default and is not
/// consulted by the serving path. The matrix and validation API give
/// operators, tests and release tooling one answer for a covered switch's
/// carrier, family, default, restoring value, capacity effect and role. Every
/// covered key is classified exactly once; the parity tests fail if one of the
/// three registries grows a key the schema does not carry.
public enum ProviderSwitchSchema {
    /// Schema identity written into JSON documents and the matrix header.
    public static let version = "darkbloom_provider_switch_schema_v1"
    /// Date stamp for the checked-in generated matrix.
    public static let matrixLastUpdated = "2026-12-17"

    // MARK: - Schema vocabulary

    /// Where an operator sets the switch.
    public enum Carrier: String, Sendable, Equatable, Codable, CaseIterable {
        /// A `DARKBLOOM_*` process environment variable.
        case environment
        /// A `provider.toml` key read through `ProviderConfig`.
        case providerConfig = "provider_config"
    }

    /// The model family or provider area the switch belongs to.
    public enum Family: String, Sendable, Equatable, Codable, CaseIterable {
        case qwen4
        case gemma4
        case mtp
        case provider
        case shared
    }

    /// How the carrier spells the value.
    public enum ValueType: String, Sendable, Equatable, Codable, CaseIterable {
        /// An environment word, parsed by the reading switch.
        case environmentWord = "environment_word"
        /// A TOML boolean.
        case boolean
        /// A model-aware tri-state (`auto` / `on` / `off`).
        case automaticTriState = "automatic_tri_state"
    }

    /// The switch's posture while unset or at its config default.
    public enum DefaultPosture: String, Sendable, Equatable, Codable, CaseIterable {
        /// Unset (or the config default) keeps the feature on.
        case on
        /// Unset (or the config default) keeps the feature off.
        case off
        /// `Qwen4KillSwitches` never marks per-model defaults on for every
        /// target; an unset key is off or follows the target's own default.
        case offOrPerModel = "off_or_per_model"
        /// The model-aware automatic posture (`mtp`).
        case auto
    }

    /// The value that restores the earlier path, mirroring the source
    /// registry's accepted restoring spellings.
    public enum Restoring: Sendable, Equatable, Codable {
        /// Exactly `0`.
        case zero
        /// `0`, `false`, `no` or `off`, trimmed and case-insensitive.
        case offWord
        /// `1`, `true`, `yes` or `on`, trimmed and case-insensitive.
        case onWord
        /// Exactly this string.
        case exactly(String)
        /// Exactly one of these strings.
        case oneOf([String])
        /// The exact TOML boolean `false`.
        case configFalse
        /// An exact TOML word, such as `off`.
        case configValue(String)

        /// The canonical restoring spelling (first when multiple apply).
        public var restoringValue: String {
            switch self {
            case .zero, .offWord: "0"
            case .onWord: "1"
            case .exactly(let value): value
            case .oneOf(let values): values.first ?? ""
            case .configFalse: "false"
            case .configValue(let value): value
            }
        }

        /// Every canonical restoring spelling.
        public var restoringValues: [String] {
            switch self {
            case .zero, .offWord, .configFalse: [restoringValue]
            case .onWord: ["1"]
            case .exactly(let value), .configValue(let value): [value]
            case .oneOf(let values): values
            }
        }

        /// Whether `value` restores the earlier path.
        public func restores(_ value: String) -> Bool {
            switch self {
            case .zero: value == "0"
            case .offWord:
                ["0", "false", "no", "off"].contains(
                    value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            case .onWord:
                ["1", "true", "yes", "on"].contains(
                    value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            case .exactly(let restoring): value == restoring
            case .oneOf(let restoring): restoring.contains(value)
            case .configFalse: value == "false"
            case .configValue(let restoring): value == restoring
            }
        }

        /// Whether an empty string is one of the explicit restoring spellings.
        /// Some environment contracts list `""` deliberately (an explicit
        /// empty value); no other restoring form accepts an empty string.
        public var permitsEmptyRestoringValue: Bool {
            if case .oneOf = self { return true }
            return false
        }

        /// How the value contract reads in the generated matrix.
        public var displayText: String {
            switch self {
            case .zero: "`0` (exact)"
            case .offWord: "`0` / `false` / `no` / `off`"
            case .onWord: "`1` / `true` / `yes` / `on`"
            case .exactly(let value): "`\(value)` (exact)"
            case .oneOf(let values):
                values.map { $0.isEmpty ? "`\"\"`" : "`\($0)`" }.joined(separator: ", ")
            case .configFalse: "`false`"
            case .configValue(let value): "`\(value)`"
            }
        }
    }

    /// What the provider's runtime registries do with this switch.
    public enum RegistryRole: String, Sendable, Equatable, Codable, CaseIterable {
        /// `Qwen4KillSwitches`: a reviewed kill switch forwarded to an
        /// installed service only at a restoring value, and accepted by
        /// reviewed serving profiles when it does not change capacity.
        case qwen4KillSwitch = "qwen4_kill_switch"
        /// `Gemma4KillSwitches`: a Gemma 4 switch accepted or rejected by
        /// reviewed serving-profile classification.
        case gemma4ServingProfile = "gemma4_serving_profile"
        /// `BetaFeatures`: a config-backed `provider.toml` toggle with a CLI
        /// projection.
        case betaConfigToggle = "beta_config_toggle"
    }

    /// One switch in the single schema.
    public struct Entry: Sendable, Equatable, Codable {
        /// Canonical unique identifier: the environment key, or
        /// `section.key` for a `provider.toml` setting.
        public let id: String
        /// The environment key or the TOML key name.
        public let key: String
        /// TOML section for a `provider_config` entry; nil for environment.
        public let configSection: String?
        public let carrier: Carrier
        public let family: Family
        public let valueType: ValueType
        public let defaultPosture: DefaultPosture
        public let restoring: Restoring
        public let changesCapacity: Bool
        public let role: RegistryRole

        public init(
            id: String,
            key: String,
            configSection: String? = nil,
            carrier: Carrier,
            family: Family,
            valueType: ValueType,
            defaultPosture: DefaultPosture,
            restoring: Restoring,
            changesCapacity: Bool,
            role: RegistryRole
        ) {
            self.id = id
            self.key = key
            self.configSection = configSection
            self.carrier = carrier
            self.family = family
            self.valueType = valueType
            self.defaultPosture = defaultPosture
            self.restoring = restoring
            self.changesCapacity = changesCapacity
            self.role = role
        }

        /// The canonical restoring spelling.
        public var restoringValue: String { restoring.restoringValue }
        /// Every canonical restoring spelling.
        public var restoringValues: [String] { restoring.restoringValues }
        /// Whether `value` restores the earlier path.
        public func restores(_ value: String) -> Bool { restoring.restores(value) }
    }

    /// A schema invariant violation. `validate()` returns none for the
    /// checked-in catalog; tests feed crafted entries to prove each check fires.
    public struct Issue: Sendable, Equatable, Codable, CustomStringConvertible {
        public enum Kind: String, Sendable, Equatable, Codable {
            case duplicateID = "duplicate_id"
            case invalidEnvironmentKey = "invalid_environment_key"
            case invalidConfigAddress = "invalid_config_address"
            case emptyRestoringValue = "empty_restoring_value"
            case roleCarrierMismatch = "role_carrier_mismatch"
            case familyMismatch = "family_mismatch"
        }

        public let kind: Kind
        public let id: String
        public let detail: String

        public var description: String { "\(kind.rawValue): \(id): \(detail)" }
    }

    /// The versioned JSON document emitted by `darkbloom config-schema --format json`.
    public struct Document: Sendable, Equatable, Codable {
        public let schema: String
        public let entries: [Entry]

        public init(schema: String = ProviderSwitchSchema.version, entries: [Entry] = ProviderSwitchSchema.entries) {
            self.schema = schema
            self.entries = entries
        }
    }

    // MARK: - The catalog

    /// Every switch in the three reviewed registries, classified exactly once:
    /// `Qwen4KillSwitches.all` then `Gemma4KillSwitches.all` then the
    /// `BetaFeatures.all` toggles.
    public static let entries: [Entry] = {
        var out: [Entry] = []
        for entry in Qwen4KillSwitches.all {
            out.append(
                Entry(
                    id: entry.key,
                    key: entry.key,
                    carrier: .environment,
                    family: family(forEnvironmentKey: entry.key),
                    valueType: .environmentWord,
                    defaultPosture: entry.onByDefault ? .on : .offOrPerModel,
                    restoring: restoring(entry.restore),
                    changesCapacity: entry.changesCapacity,
                    role: .qwen4KillSwitch
                ))
        }
        for entry in Gemma4KillSwitches.all {
            out.append(
                Entry(
                    id: entry.key,
                    key: entry.key,
                    carrier: .environment,
                    family: family(forEnvironmentKey: entry.key),
                    valueType: .environmentWord,
                    defaultPosture: entry.onByDefault ? .on : .off,
                    restoring: restoring(entry.restore),
                    changesCapacity: entry.changesCapacity,
                    role: .gemma4ServingProfile
                ))
        }
        out.append(
            contentsOf: [
                Entry(
                    id: "gemma_optimizations.prefill_layer18",
                    key: "prefill_layer18",
                    configSection: "gemma_optimizations",
                    carrier: .providerConfig,
                    family: .gemma4,
                    valueType: .boolean,
                    defaultPosture: .on,
                    restoring: .configFalse,
                    changesCapacity: false,
                    role: .betaConfigToggle
                ),
                Entry(
                    id: "gemma_optimizations.weighted_r1",
                    key: "weighted_r1",
                    configSection: "gemma_optimizations",
                    carrier: .providerConfig,
                    family: .gemma4,
                    valueType: .boolean,
                    defaultPosture: .on,
                    restoring: .configFalse,
                    changesCapacity: false,
                    role: .betaConfigToggle
                ),
                Entry(
                    id: "backend.mtp_mode",
                    key: "mtp_mode",
                    configSection: "backend",
                    carrier: .providerConfig,
                    family: .mtp,
                    valueType: .automaticTriState,
                    defaultPosture: .auto,
                    restoring: .configValue("off"),
                    changesCapacity: false,
                    role: .betaConfigToggle
                ),
                Entry(
                    id: "provider.pressure_signals",
                    key: "pressure_signals",
                    configSection: "provider",
                    carrier: .providerConfig,
                    family: .provider,
                    valueType: .boolean,
                    defaultPosture: .off,
                    restoring: .configFalse,
                    changesCapacity: false,
                    role: .betaConfigToggle
                ),
                Entry(
                    id: "provider.oom_containment",
                    key: "oom_containment",
                    configSection: "provider",
                    carrier: .providerConfig,
                    family: .provider,
                    valueType: .boolean,
                    defaultPosture: .on,
                    restoring: .configFalse,
                    changesCapacity: false,
                    role: .betaConfigToggle
                ),
            ])
        return out
    }()

    /// Fast lookup by canonical id.
    public static let byID: [String: Entry] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.id, $0) })

    public static func entry(id: String) -> Entry? { byID[id] }

    public static func entries(for carrier: Carrier) -> [Entry] {
        entries.filter { $0.carrier == carrier }
    }

    public static func entries(for family: Family) -> [Entry] {
        entries.filter { $0.family == family }
    }

    private static func family(forEnvironmentKey key: String) -> Family {
        if key.hasPrefix("DARKBLOOM_QWEN4_") { return .qwen4 }
        if key.hasPrefix("DARKBLOOM_GEMMA4_") || key.hasPrefix("DARKBLOOM_GEMMA_") { return .gemma4 }
        return .shared
    }

    private static func restoring(_ restore: Qwen4KillSwitches.Restore) -> Restoring {
        switch restore {
        case .zero: .zero
        case .offWord: .offWord
        case .onWord: .onWord
        case .exactly(let value): .exactly(value)
        case .oneOf(let values): .oneOf(values)
        }
    }

    private static func restoring(_ restore: Gemma4KillSwitches.Restore) -> Restoring {
        switch restore {
        case .zero: .zero
        case .offWord: .offWord
        case .exactly(let value): .exactly(value)
        case .oneOf(let values): .oneOf(values)
        }
    }

    // MARK: - Validation

    /// Check every schema invariant against `entries` (the catalog by default).
    public static func validate(_ entries: [Entry] = ProviderSwitchSchema.entries) -> [Issue] {
        var issues: [Issue] = []
        var seen = Set<String>()
        for entry in entries {
            if !seen.insert(entry.id).inserted {
                issues.append(Issue(kind: .duplicateID, id: entry.id, detail: "id appears more than once"))
            }
            let values = entry.restoringValues
            if values.isEmpty
                || (!entry.restoring.permitsEmptyRestoringValue
                    && values.contains(where: { $0.isEmpty }))
            {
                issues.append(
                    Issue(
                        kind: .emptyRestoringValue, id: entry.id,
                        detail: "restoring values must be non-empty unless an explicit .oneOf spelling is empty"))
            }
            switch entry.carrier {
            case .environment:
                if entry.role == .betaConfigToggle {
                    issues.append(
                        Issue(
                            kind: .roleCarrierMismatch, id: entry.id,
                            detail: "beta_config_toggle must be a provider_config entry"))
                }
                if entry.id != entry.key || !entry.key.hasPrefix("DARKBLOOM_")
                    || entry.key.contains(where: { $0.isWhitespace })
                {
                    issues.append(
                        Issue(
                            kind: .invalidEnvironmentKey, id: entry.id,
                            detail: "environment id must equal a DARKBLOOM_ key without whitespace"))
                }
                if entry.configSection != nil {
                    issues.append(
                        Issue(
                            kind: .invalidConfigAddress, id: entry.id,
                            detail: "environment entry must not carry a config section"))
                }
                let expected = family(forEnvironmentKey: entry.key)
                if entry.family != expected {
                    issues.append(
                        Issue(
                            kind: .familyMismatch, id: entry.id,
                            detail: "family \(entry.family.rawValue) does not match key prefix (\(expected.rawValue))"))
                }
            case .providerConfig:
                if entry.role != .betaConfigToggle {
                    issues.append(
                        Issue(
                            kind: .roleCarrierMismatch, id: entry.id,
                            detail: "provider_config entries are beta_config_toggle"))
                }
                guard let section = entry.configSection, !section.isEmpty, !entry.key.isEmpty,
                    entry.id == "\(section).\(entry.key)"
                else {
                    issues.append(
                        Issue(
                            kind: .invalidConfigAddress, id: entry.id,
                            detail: "provider_config id must be section.key with non-empty parts"))
                    continue
                }
            }
        }
        return issues
    }

    // MARK: - Rendering

    /// The single versioned JSON document. Deterministic key ordering.
    public static func jsonData(prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(Document())
    }

    /// Deterministic Markdown matrix for the checked-in reference document.
    public static func markdownMatrix(lastUpdated: String = matrixLastUpdated) -> String {
        let ordered = entries.sorted {
            if $0.carrier != $1.carrier {
                return carrierRank($0.carrier) < carrierRank($1.carrier)
            }
            return $0.id < $1.id
        }
        var lines: [String] = []
        lines.append("# Provider switch schema matrix")
        lines.append("")
        lines.append("> Last updated: \(lastUpdated)")
        lines.append("")
        lines.append("Generated from `ProviderSwitchSchema.entries` (schema `\(version)`) by")
        lines.append("`darkbloom config-schema --format markdown`. Do not edit by hand. Scope is")
        lines.append("exactly `Qwen4KillSwitches.all`, `Gemma4KillSwitches.all` and")
        lines.append("`BetaFeatures.all`; LaunchAgent passthrough-only switches,")
        lines.append("`Gemma4KillSwitches.ignoredServingProfileKeys` and beta environment")
        lines.append("alternatives are outside this schema. The schema is read-only and changes")
        lines.append("no setting.")
        lines.append("")
        lines.append("## Summary")
        lines.append("")
        lines.append("| Group | Count |")
        lines.append("|---|---|")
        let environment = entries.filter { $0.carrier == .environment }
        let config = entries.filter { $0.carrier == .providerConfig }
        lines.append("| Total entries | \(entries.count) |")
        lines.append("| Environment switches | \(environment.count) |")
        lines.append("| `provider.toml` toggles | \(config.count) |")
        lines.append("| Changes capacity | \(entries.filter(\.changesCapacity).count) |")
        lines.append("| On by default | \(entries.filter { $0.defaultPosture == .on }.count) |")
        lines.append(
            "| Off or per-model by default | \(entries.filter { $0.defaultPosture == .off || $0.defaultPosture == .offOrPerModel }.count) |"
        )
        lines.append("| Automatic | \(entries.filter { $0.defaultPosture == .auto }.count) |")
        lines.append("")
        lines.append("| Family | Environment | `provider.toml` |")
        lines.append("|---|---|---|")
        for family in Family.allCases {
            let env = environment.filter { $0.family == family }.count
            let cfg = config.filter { $0.family == family }.count
            if env + cfg > 0 {
                lines.append("| \(family.rawValue) | \(env) | \(cfg) |")
            }
        }
        lines.append("")
        lines.append("Role legend: `qwen4_kill_switch` is forwarded to an installed service only")
        lines.append("at a restoring value (and keeps a reviewed profile when it does not change")
        lines.append("capacity); `gemma4_serving_profile` classifies reviewed serving profiles;")
        lines.append("`beta_config_toggle` is a `provider.toml` beta feature.")
        lines.append("")
        lines.append("| Key | Carrier | Family | Value | Default | Restoring value | Capacity | Role |")
        lines.append("|---|---|---|---|---|---|---|---|")
        for entry in ordered {
            let cells = [
                "`\(entry.id)`",
                entry.carrier.rawValue,
                entry.family.rawValue,
                entry.valueType.rawValue,
                entry.defaultPosture.rawValue,
                entry.restoring.displayText,
                entry.changesCapacity ? "yes" : "no",
                entry.role.rawValue,
            ]
            lines.append("| " + cells.joined(separator: " | ") + " |")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func carrierRank(_ carrier: Carrier) -> Int {
        switch carrier {
        case .environment: 0
        case .providerConfig: 1
        }
    }
}
