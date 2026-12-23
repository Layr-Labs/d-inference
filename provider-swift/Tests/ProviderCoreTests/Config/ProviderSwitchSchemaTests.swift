// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// The single provider switch/config schema is a faithful projection of the
/// three source registries, stays internally consistent, and renders the
/// checked-in matrix deterministically.
@Suite("Provider switch schema")
struct ProviderSwitchSchemaTests {
    static let repository: URL = {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while root.lastPathComponent != "provider-swift", root.path != "/" { root.deleteLastPathComponent() }
        return root.deletingLastPathComponent()
    }()

    static let candidateValues = [
        "0", "1", "2", "4", "5", "16", "64", "100", "16384", "off", " OFF ",
        "false", "no", "on", "true", "yes", "", "junk",
    ]

    static func environmentEntry(
        _ key: String,
        family: ProviderSwitchSchema.Family = .shared,
        restoring: ProviderSwitchSchema.Restoring = .offWord,
        capacity: Bool = false,
        role: ProviderSwitchSchema.RegistryRole = .qwen4KillSwitch
    ) -> ProviderSwitchSchema.Entry {
        ProviderSwitchSchema.Entry(
            id: key,
            key: key,
            carrier: .environment,
            family: family,
            valueType: .environmentWord,
            defaultPosture: .offOrPerModel,
            restoring: restoring,
            changesCapacity: capacity,
            role: role
        )
    }

    // MARK: - Catalog and parity with the source registries

    @Test func catalogScopeIsExactlyTheThreeReviewedRegistries() {
        let qwenKeys = Set(Qwen4KillSwitches.all.map(\.key))
        let gemmaKeys = Set(Gemma4KillSwitches.all.map(\.key))
        let betaIDs = Set(BetaFeatures.all.compactMap { feature -> String? in
            guard let address = feature.configAddress else { return nil }
            return "\(address.section).\(address.key)"
        })
        #expect(Set(ProviderSwitchSchema.entries.map(\.id)) == qwenKeys.union(gemmaKeys).union(betaIDs))
        // Documented exclusions stay out of the catalog rather than being
        // silently classified with guessed metadata.
        #expect(ProviderSwitchSchema.entry(id: "DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL") == nil)
        #expect(ProviderSwitchSchema.entry(id: "DARKBLOOM_PREFIX_CACHE") == nil)
        #expect(ProviderSwitchSchema.entry(id: "DARKBLOOM_CBV2_MTP") == nil)
    }

    @Test func catalogIsValidAndCoversEverySourceRegistryEntryOnce() {
        let entries = ProviderSwitchSchema.entries
        #expect(entries.count
            == Qwen4KillSwitches.all.count + Gemma4KillSwitches.all.count + BetaFeatures.all.count)
        #expect(entries.count == 287)
        #expect(Set(entries.map(\.id)).count == entries.count)
        #expect(ProviderSwitchSchema.validate(entries).isEmpty)
        #expect(ProviderSwitchSchema.byID.count == entries.count)

        let environment = ProviderSwitchSchema.entries(for: .environment)
        let config = ProviderSwitchSchema.entries(for: .providerConfig)
        #expect(environment.count == Qwen4KillSwitches.all.count + Gemma4KillSwitches.all.count)
        #expect(config.count == BetaFeatures.all.count)
        #expect(Set(environment.map(\.key)).count == environment.count)

        let qwenKeys = Qwen4KillSwitches.all.map(\.key)
        #expect(entries.filter { $0.role == .qwen4KillSwitch }.map(\.key) == qwenKeys)
        let gemmaKeys = Gemma4KillSwitches.all.map(\.key)
        #expect(entries.filter { $0.role == .gemma4ServingProfile }.map(\.key) == gemmaKeys)
        #expect(entries.filter { $0.role == .betaConfigToggle }.count == BetaFeatures.all.count)
    }

    @Test func qwen4EntriesMatchTheSourceRegistry() {
        for source in Qwen4KillSwitches.all {
            guard let entry = ProviderSwitchSchema.entry(id: source.key) else {
                Issue.record("missing schema entry for \(source.key)")
                continue
            }
            #expect(entry.carrier == .environment)
            #expect(entry.role == .qwen4KillSwitch)
            #expect(entry.valueType == .environmentWord)
            #expect(entry.defaultPosture == (source.onByDefault ? .on : .offOrPerModel), "\(source.key)")
            #expect(entry.changesCapacity == source.changesCapacity, "\(source.key)")
            #expect(entry.restoringValue == source.restoringValue, "\(source.key)")
            #expect(entry.restoringValues == source.restoringValues, "\(source.key)")
            for value in Self.candidateValues {
                #expect(entry.restores(value) == source.restores(value), "\(source.key)=\(value)")
            }
            #expect(entry.family == Self.expectedFamily(source.key), "\(source.key)")
        }
    }

    @Test func gemma4EntriesMatchTheSourceRegistry() {
        for source in Gemma4KillSwitches.all {
            guard let entry = ProviderSwitchSchema.entry(id: source.key) else {
                Issue.record("missing schema entry for \(source.key)")
                continue
            }
            #expect(entry.carrier == .environment)
            #expect(entry.role == .gemma4ServingProfile)
            #expect(entry.valueType == .environmentWord)
            #expect(entry.defaultPosture == (source.onByDefault ? .on : .off), "\(source.key)")
            #expect(entry.changesCapacity == source.changesCapacity, "\(source.key)")
            #expect(entry.restoringValue == source.restoringValue, "\(source.key)")
            #expect(entry.restoringValues == source.restoringValues, "\(source.key)")
            for value in Self.candidateValues {
                #expect(entry.restores(value) == source.restores(value), "\(source.key)=\(value)")
            }
            #expect(entry.family == Self.expectedFamily(source.key), "\(source.key)")
        }
    }

    @Test func betaConfigEntriesMatchBetaFeaturesAndDefaults() {
        let config = ProviderConfig(provider: ProviderSettings(name: "schema-test"))
        let features = BetaFeatures.all
        let entries = ProviderSwitchSchema.entries.filter { $0.role == .betaConfigToggle }
        #expect(entries.count == features.count)
        for feature in features {
            guard let address = feature.configAddress else {
                Issue.record("beta feature \(feature.id) has no config address")
                continue
            }
            let id = "\(address.section).\(address.key)"
            guard let entry = ProviderSwitchSchema.entry(id: id) else {
                Issue.record("missing schema entry for beta feature \(feature.id) at \(id)")
                continue
            }
            #expect(entry.carrier == .providerConfig)
            #expect(entry.key == address.key)
            #expect(entry.configSection == address.section)
            #expect(entry.changesCapacity == false)
            #expect(!entry.restoringValues.isEmpty)
            #expect(entry.restores(entry.restoringValue), "\(id)")
            let state: ProviderSwitchSchema.DefaultPosture =
                switch feature.state(in: config) {
                case .on: .on
                case .off: .off
                case .auto: .auto
                }
            #expect(entry.defaultPosture == state, "\(feature.id)")
            #expect(entry.valueType == (feature.id == "mtp" ? .automaticTriState : .boolean))
        }
        #expect(ProviderSwitchSchema.entry(id: "gemma_optimizations.prefill_layer18")?.family == .gemma4)
        #expect(ProviderSwitchSchema.entry(id: "gemma_optimizations.weighted_r1")?.family == .gemma4)
        #expect(ProviderSwitchSchema.entry(id: "backend.mtp_mode")?.family == .mtp)
        #expect(ProviderSwitchSchema.entry(id: "provider.pressure_signals")?.family == .provider)
        #expect(ProviderSwitchSchema.entry(id: "provider.oom_containment")?.family == .provider)
        #expect(ProviderSwitchSchema.entry(id: "provider.oom_containment")?.defaultPosture == .on)
        #expect(ProviderSwitchSchema.entry(id: "provider.oom_containment")?.restores("false") == true)
        #expect(ProviderSwitchSchema.entry(id: "backend.mtp_mode")?.restores("off") == true)
        #expect(ProviderSwitchSchema.entry(id: "backend.mtp_mode")?.restores(" OFF ") == false)
        #expect(ProviderSwitchSchema.entry(id: "backend.mtp_mode")?.restores("on") == false)
        #expect(ProviderSwitchSchema.entry(id: "provider.pressure_signals")?.restores("false") == true)
        #expect(ProviderSwitchSchema.entry(id: "provider.pressure_signals")?.restores(" FALSE ") == false)
        #expect(ProviderSwitchSchema.entry(id: "provider.pressure_signals")?.restores("true") == false)
        #expect(ProviderSwitchSchema.entry(id: "gemma_optimizations.weighted_r1")?.restores("false") == true)
        #expect(ProviderSwitchSchema.entry(id: "gemma_optimizations.weighted_r1")?.restores(" FALSE ") == false)
        #expect(ProviderSwitchSchema.entry(id: "gemma_optimizations.weighted_r1")?.restores("true") == false)
    }

    // MARK: - Runtime registry behavior matches the schema

    @Test func qwen4ServiceForwardingUsesSchemaRestoringValues() {
        for entry in ProviderSwitchSchema.entries where entry.role == .qwen4KillSwitch {
            for value in entry.restoringValues {
                let forwarded = LaunchAgent.passthroughEnvironment(
                    from: [entry.key: value], qwen4ResidencyProjected: false)[entry.key]
                #expect(forwarded == value, "\(entry.key)=\(value) must be forwarded")
            }
            let nonRestoring = ["junk", "4096", entry.restoringValue == "1" ? "0" : "1"]
                .first { !entry.restores($0) }!
            let rejected = LaunchAgent.passthroughEnvironment(
                from: [entry.key: nonRestoring], qwen4ResidencyProjected: false)[entry.key]
            #expect(rejected == nil, "\(entry.key)=\(nonRestoring) must not be forwarded")
        }
    }

    @Test func servingProfileClassificationMatchesSchema() {
        for entry in ProviderSwitchSchema.entries where entry.carrier == .environment {
            for value in Self.candidateValues {
                let expected = !entry.changesCapacity
                    && (entry.restores(value) || (entry.defaultPosture == .on && value == "1"))
                switch entry.role {
                case .qwen4KillSwitch:
                    #expect(
                        Qwen4KillSwitches.keepsServingProfile(key: entry.key, value: value) == expected,
                        "\(entry.key)=\(value)")
                case .gemma4ServingProfile:
                    #expect(
                        Gemma4KillSwitches.keepsServingProfile(key: entry.key, value: value) == expected,
                        "\(entry.key)=\(value)")
                case .betaConfigToggle:
                    Issue.record("\(entry.key) should not be an environment entry")
                }
            }
        }
    }

    // MARK: - Validation catches malformed schemas

    @Test func validationRejectsMalformedEntries() {
        let valid = Self.environmentEntry("DARKBLOOM_QWEN4_TEST_SWITCH", family: .qwen4)
        #expect(ProviderSwitchSchema.validate([valid]).isEmpty)

        let duplicate = ProviderSwitchSchema.validate([valid, valid])
        #expect(duplicate.contains { $0.kind == .duplicateID && $0.id == valid.id })

        let badKey = Self.environmentEntry("QWEN4_TEST_SWITCH", family: .qwen4)
        let badKeyIssues = ProviderSwitchSchema.validate([badKey])
        #expect(badKeyIssues.contains { $0.kind == .invalidEnvironmentKey })

        let mismatch = Self.environmentEntry("DARKBLOOM_QWEN4_TEST_SWITCH", family: .shared)
        #expect(ProviderSwitchSchema.validate([mismatch]).contains { $0.kind == .familyMismatch })

        let emptyRestoring = Self.environmentEntry(
            "DARKBLOOM_QWEN4_TEST_SWITCH", family: .qwen4, restoring: .oneOf([]))
        #expect(ProviderSwitchSchema.validate([emptyRestoring]).contains { $0.kind == .emptyRestoringValue })

        let emptyExact = Self.environmentEntry(
            "DARKBLOOM_QWEN4_TEST_SWITCH", family: .qwen4, restoring: .exactly(""))
        #expect(ProviderSwitchSchema.validate([emptyExact]).contains { $0.kind == .emptyRestoringValue })

        let explicitEmptyOneOf = Self.environmentEntry(
            "DARKBLOOM_GEMMA4_TEST_SWITCH", family: .gemma4, restoring: .oneOf(["0", ""]),
            role: .gemma4ServingProfile)
        #expect(ProviderSwitchSchema.validate([explicitEmptyOneOf]).isEmpty)
        #expect(explicitEmptyOneOf.restores("") == true)
        #expect(explicitEmptyOneOf.restoringValue == "0")

        let wrongRole = Self.environmentEntry(
            "DARKBLOOM_QWEN4_TEST_SWITCH", family: .qwen4, role: .betaConfigToggle)
        #expect(ProviderSwitchSchema.validate([wrongRole]).contains { $0.kind == .roleCarrierMismatch })

        let missingSection = ProviderSwitchSchema.Entry(
            id: "mtp_mode",
            key: "mtp_mode",
            carrier: .providerConfig,
            family: .mtp,
            valueType: .automaticTriState,
            defaultPosture: .auto,
            restoring: .configValue("off"),
            changesCapacity: false,
            role: .betaConfigToggle
        )
        #expect(ProviderSwitchSchema.validate([missingSection]).contains { $0.kind == .invalidConfigAddress })

        let wrongID = ProviderSwitchSchema.Entry(
            id: "backend.wrong",
            key: "mtp_mode",
            configSection: "backend",
            carrier: .providerConfig,
            family: .mtp,
            valueType: .automaticTriState,
            defaultPosture: .auto,
            restoring: .configValue("off"),
            changesCapacity: false,
            role: .betaConfigToggle
        )
        #expect(ProviderSwitchSchema.validate([wrongID]).contains { $0.kind == .invalidConfigAddress })

        let wrongConfigRole = ProviderSwitchSchema.Entry(
            id: "backend.mtp_mode",
            key: "mtp_mode",
            configSection: "backend",
            carrier: .providerConfig,
            family: .mtp,
            valueType: .automaticTriState,
            defaultPosture: .auto,
            restoring: .configValue("off"),
            changesCapacity: false,
            role: .qwen4KillSwitch
        )
        #expect(ProviderSwitchSchema.validate([wrongConfigRole]).contains { $0.kind == .roleCarrierMismatch })
    }

    // MARK: - Document and checked-in matrix

    @Test func jsonDocumentRoundTripsWithTheSchemaVersion() throws {
        let data = try ProviderSwitchSchema.jsonData()
        let decoded = try JSONDecoder().decode(ProviderSwitchSchema.Document.self, from: data)
        #expect(decoded == ProviderSwitchSchema.Document())
        #expect(decoded.schema == ProviderSwitchSchema.version)
        #expect(decoded.entries == ProviderSwitchSchema.entries)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"schema\" : \"\(ProviderSwitchSchema.version)\""))
        #expect(text.contains("\"DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB\""))
    }

    @Test func matrixIsDeterministicAndMatchesCheckedInDocument() throws {
        let matrix = ProviderSwitchSchema.markdownMatrix()
        #expect(matrix == ProviderSwitchSchema.markdownMatrix())
        #expect(matrix.hasPrefix("# Provider switch schema matrix\n\n> Last updated: "))
        #expect(matrix.contains("| Total entries | 287 |"))
        #expect(matrix.contains("| On by default | 180 |"))
        #expect(matrix.contains("| Off or per-model by default | 106 |"))
        #expect(matrix.contains("| `DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB` |"))
        #expect(matrix.contains("| `DARKBLOOM_QWEN4_MULTIROW` | environment | qwen4 | environment_word | on |"))
        #expect(matrix.contains("| `DARKBLOOM_GEMMA4_NAX_ROW_MAP` | environment | gemma4 | environment_word | on |"))
        #expect(matrix.contains("| `DARKBLOOM_GEMMA4_NATIVE_ENCODER` |"))
        #expect(matrix.contains("| `backend.mtp_mode` |"))

        let documentURL = Self.repository.appendingPathComponent("docs/reference/provider-switch-schema.md")
        if ProcessInfo.processInfo.environment["DARKBLOOM_WRITE_SCHEMA_MATRIX"] == "1" {
            try FileManager.default.createDirectory(
                at: documentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try matrix.write(to: documentURL, atomically: true, encoding: .utf8)
        }
        let checkedIn = try String(contentsOf: documentURL, encoding: .utf8)
        #expect(checkedIn == matrix, "run `darkbloom config-schema --format markdown > docs/reference/provider-switch-schema.md`")
    }

    private static func expectedFamily(_ key: String) -> ProviderSwitchSchema.Family {
        if key.hasPrefix("DARKBLOOM_QWEN4_") { return .qwen4 }
        if key.hasPrefix("DARKBLOOM_GEMMA4_") || key.hasPrefix("DARKBLOOM_GEMMA_") { return .gemma4 }
        return .shared
    }
}
