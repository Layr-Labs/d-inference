// Copyright © 2026 Eigen Labs.
import Foundation
import ProviderAppAttest
import Testing

@testable import ProviderCore

/// The activation matrix describes every LaunchAgent-forwarded switch from the
/// production forwarding functions themselves, keeps foreground and installed
/// service behavior distinct, and stays in step with the configuration docs.
@Suite("Provider switch activation matrix")
struct ProviderSwitchActivationMatrixTests {
    static let rows = ProviderSwitchActivationMatrix.rows()
    static let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })

    static var repository: URL {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.path != "/" {
            if FileManager.default.fileExists(
                atPath: url.appendingPathComponent("provider-swift/Package.swift").path) {
                return url
            }
            url.deleteLastPathComponent()
        }
        return url
    }

    @Test func matrixCoversEveryForwardingKeyOnce() {
        let rows = Self.rows
        let keys = rows.map(\.key)
        #expect(keys == keys.sorted())
        #expect(Set(keys).count == keys.count)
        let expected = Set(LaunchAgent.passthroughEnvKeys)
            .union(Qwen4KillSwitches.all.map(\.key))
            .union(Gemma4KillSwitches.all.map(\.key))
            .union(ProviderSwitchActivationMatrix.specialKeys)
        #expect(Set(keys) == expected)
        for row in rows {
            // Shipping-profile keys are also probed at their installed value and rollback,
            // and keys that forward exact values only at each of them.
            let probes = ProviderSwitchActivationMatrix.probeValues
            let shipped = SDKFeatureDefaults.shippingSettings[row.key].map { [$0.value, $0.rollback] } ?? []
            var expectedProbes = probes
            for value in shipped + Self.exactValues(row.key).sorted() where !expectedProbes.contains(value) {
                expectedProbes.append(value)
            }
            #expect(row.cells.map(\.input) == expectedProbes, "\(row.key)")
        }
    }

    /// The values a key's rule accepts, where it lists them.
    static func exactValues(_ key: String) -> Set<String> {
        guard case .exactValues(let accepted)? = LaunchAgentForwardingRegistry.sweepRules[key]
            ?? LaunchAgentForwardingRegistry.shippingProfileRules[key] else { return [] }
        return accepted
    }

    /// Also those the shared spellings lack, as `2112`, `4160` and `6208`.
    @Test func everyExactValueAKeyAcceptsIsProbedAndForwarded() {
        let shared = Set(ProviderSwitchActivationMatrix.probeValues)
        #expect(!Self.exactValues(SDKFeatureDefaults.sharedStepTokensKey).isSubset(of: shared))
        for key in LaunchAgentForwardingRegistry.sweepRules.keys {
            let accepted = Self.exactValues(key)
            #expect(accepted.isSubset(of: Self.byKey[key]?.serviceForwardedValues ?? []), "\(key)")
        }
    }

    /// The matrix probes operator input only. An operator's rollback of a
    /// shipping-profile key always reaches the service; the profile's own value
    /// does so only where the key's own rule already forwarded it, because a
    /// profile value is not operator input and never written into a plist.
    @Test func shippingProfileKeysForwardOperatorRollbacksButNotProfileValues() {
        for setting in SDKFeatureDefaults.shippingSettings.values {
            guard let row = Self.byKey[setting.key] else {
                Issue.record("missing shipping-profile key \(setting.key)")
                continue
            }
            let forwarded = row.serviceForwardedValues
            if let kill = Qwen4KillSwitches.byKey[setting.key] {
                #expect(row.rule == .restoringOnly, "\(setting.key)")
                #expect(setting.rollback == setting.value || kill.restores(setting.rollback), "\(setting.key)")
                #expect(forwarded.contains(setting.value) == kill.restores(setting.value), "\(setting.key)")
            } else if LaunchAgentForwardingRegistry.shippingProfileRules[setting.key] != nil {
                #expect(row.rule == .selectedValues, "\(setting.key)")
                // `0` too, where it stands for another way back.
                let zero = LaunchAgentForwardingRegistry.zeroStandsFor[setting.key] == nil ? [] : ["0"]
                #expect(Set(forwarded) == Set([setting.rollback] + zero), "\(setting.key)")
            } else {
                // Keys with their own rule (scheduler sizes, the stripe, typed sweep
                // values) forwarded the profile's value before the profile existed.
                #expect(forwarded.contains(setting.value), "\(setting.key)")
            }
            if setting.rollback != setting.value {
                #expect(forwarded.contains(setting.rollback), "\(setting.key)")
            }
        }
    }

    @Test func everyCellMatchesTheProductionForwardingFunctions() {
        let injected: Set<String> = []
        for row in Self.rows {
            for cell in row.cells {
                let environment = [row.key: cell.input]
                let passthrough = LaunchAgent.passthroughEnvironment(
                    from: environment, injected: injected, qwen4ResidencyProjected: false)[row.key]
                let deterministic = ProviderSwitchActivationMatrix.installedServiceEnvironment(environment)
                let production = ProviderSwitchActivationMatrix.productionServicePlistEnvironment(environment)
                #expect(cell.passthrough == passthrough, "\(row.key)=\(cell.input)")
                #expect(deterministic == production, "\(row.key)=\(cell.input)")
                #expect(cell.installedService == production[row.key], "\(row.key)=\(cell.input)")
                #expect(cell.keepsReviewedProfile
                    == ServingPerformanceProfiles.runtimeOverridesAreAbsent(
                        environment, modelType: nil, injected: injected),
                    "\(row.key)=\(cell.input)")
                for modelType in ProviderSwitchActivationMatrix.qwen4ProfileModelTypes {
                    #expect(cell.keepsReviewedProfileForQwen4ModelTypes
                        == ServingPerformanceProfiles.runtimeOverridesAreAbsent(
                            environment, modelType: modelType, injected: injected),
                        "\(row.key)=\(cell.input) modelType=\(modelType)")
                }
                #expect(cell.differsFromForeground
                    == (!cell.input.isEmpty && cell.installedService != cell.input),
                    "\(row.key)=\(cell.input)")
            }
            #expect(row.serviceForwardedValues
                == row.cells.filter { $0.installedService != nil }.map(\.input), "\(row.key)")
            #expect(row.foregroundDivergentValues
                == row.cells.filter(\.differsFromForeground).map(\.input), "\(row.key)")
            #expect(row.profileDroppedValues
                == row.cells.filter {
                    !$0.keepsReviewedProfile || !$0.keepsReviewedProfileForQwen4ModelTypes
                }.map(\.input), "\(row.key)")
            #expect(row.profileDroppedValuesForQwen4ModelTypes
                == row.cells.filter { !$0.keepsReviewedProfileForQwen4ModelTypes }.map(\.input),
                "\(row.key)")
            #expect(row.profileModelTypeDependentValues
                == row.cells.filter {
                    $0.keepsReviewedProfile != $0.keepsReviewedProfileForQwen4ModelTypes
                }.map(\.input), "\(row.key)")
        }
    }

    @Test func rulesClassifyEveryForwardingPath() {
        let verbatimWithEmpty = Set(Self.rows.filter { $0.rule == .verbatimIncludingEmpty }.map(\.key))
        let expectedVerbatimWithEmpty = Set([
            "DARKBLOOM_GEMMA4_NAX_ROW_MAP",
            ToolSchemaNormalization.passthroughEnvironmentKey,
        ]).union(LaunchAgentForwardingRegistry.exactInferenceOverrides)
        #expect(verbatimWithEmpty == expectedVerbatimWithEmpty)
        let servicePlistOnly = Set(Self.rows.filter { $0.rule == .servicePlistOnly }.map(\.key))
        #expect(servicePlistOnly == [MixedPrefillPolicy.modelKey])
        let canonicalized = Set(Self.rows.filter { $0.rule == .canonicalized }.map(\.key))
        #expect(canonicalized == [SystemMemory.availabilityEnvironmentKey])
        let qwen4BoundedStorageOverrides: Set<String> = [
            "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB",
            "DARKBLOOM_CBV2_AUX_VM_PAGES",
            "DARKBLOOM_CBV2_LEAF_FIRST",
            "DARKBLOOM_CBV2_MANIFEST_BOUNDS",
            "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX",
        ]
        let selected = Set(Self.rows.filter { $0.rule == .selectedValues }.map(\.key))
        let expectedSelected = Set([
            EngineV2Factory.qwen4A3BStripeKey,
            Qwen4NetworkPolicy.tiersKey,
            Qwen4NetworkPolicy.concurrencyKey,
            AppAttestWorkerSelection.qualificationEnvironment,
            GemmaOptimizationEnvironment.safeR1Key,
            CapacityHeartbeatThrottle.environmentKey,
            PrefixCachePolicy.statsIntervalEnvironmentFlag,
        ]).union(qwen4BoundedStorageOverrides)
            // Typed sweep values and shipping-profile rollbacks forward exact values;
            // the reviewed arms forward their canonical on token or `0`
            // (`Qwen4ExpProductionArms.forwarding`).
            .union(LaunchAgentForwardingRegistry.sweepRules.keys)
            .union(LaunchAgentForwardingRegistry.shippingProfileRules.keys)
            .union(LaunchAgentForwardingRegistry.installedArmKeys)
        #expect(selected == expectedSelected)
        let restoringOnly = Set(Self.rows.filter { $0.rule == .restoringOnly }.map(\.key))
        let expectedRestoring = Set(Qwen4KillSwitches.all.map(\.key)
            .filter { !LaunchAgent.passthroughEnvKeys.contains($0) && !qwen4BoundedStorageOverrides.contains($0) })
        #expect(restoringOnly == expectedRestoring)
        let neverForwarded = Set(Self.rows.filter { $0.rule == .neverForwarded }.map(\.key))
        let expectedNever = Set([MixedPrefillPolicy.globalKey]).union(
            Gemma4KillSwitches.all.map(\.key).filter { !LaunchAgent.passthroughEnvKeys.contains($0) })
        #expect(neverForwarded == expectedNever)
        let allowed = Set(LaunchAgent.passthroughEnvKeys)
        let verbatim = Set(Self.rows.filter { $0.rule == .verbatimNonEmpty }.map(\.key))
        let expectedVerbatim = allowed
            .subtracting(verbatimWithEmpty)
            .subtracting(servicePlistOnly)
            .subtracting(canonicalized)
            .subtracting(selected)
            .subtracting(restoringOnly)
        #expect(verbatim == expectedVerbatim)
        #expect(verbatim.count + verbatimWithEmpty.count + servicePlistOnly.count
            + canonicalized.count + selected.count + restoringOnly.count + neverForwarded.count == Self.rows.count)
    }

    @Test func qwen4CatalogSwitchesForwardOnlyRestoringValues() {
        for entry in Qwen4KillSwitches.all {
            guard let row = Self.byKey[entry.key] else {
                Issue.record("missing Qwen4 key \(entry.key)")
                continue
            }
            let catalog = row.catalogs.first { $0.name == "Qwen4KillSwitches" }
            #expect(catalog?.restoringValues == entry.restoringValues, "\(entry.key)")
            #expect(catalog?.changesCapacity == entry.changesCapacity, "\(entry.key)")
            #expect(catalog?.onByDefault == entry.onByDefault, "\(entry.key)")
            let allowlisted = row.serviceAllowlisted
            for value in entry.restoringValues {
                let cell = ProviderSwitchActivationMatrix.probe(key: entry.key, value: value)
                #expect(cell.installedService == value, "\(entry.key)=\(value)")
                #expect(cell.passthrough == value, "\(entry.key)=\(value)")
            }
            let qwen4BoundedStorageOverrides: Set<String> = [
                "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB",
                "DARKBLOOM_CBV2_AUX_VM_PAGES",
                "DARKBLOOM_CBV2_LEAF_FIRST",
                "DARKBLOOM_CBV2_MANIFEST_BOUNDS",
                "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX",
            ]
            if !allowlisted {
                if qwen4BoundedStorageOverrides.contains(entry.key) {
                    #expect(row.rule == .selectedValues, "\(entry.key)")
                } else {
                    #expect(row.rule == .restoringOnly, "\(entry.key)")
                    let other = entry.restoringValue == "1" ? "0" : "1"
                    if !entry.restoringValues.contains(other) {
                        #expect(ProviderSwitchActivationMatrix.probe(key: entry.key, value: other)
                            .installedService == nil, "\(entry.key)=\(other)")
                    }
                }
                #expect(row.suppressedWhenInjected, "\(entry.key)")
            }
        }
        let a3bOptIn = ProviderSwitchActivationMatrix.probe(key: "DARKBLOOM_QWEN4_HC_RPT8", value: "1")
        #expect(a3bOptIn.passthrough == nil)
        #expect(a3bOptIn.installedService == nil)
        #expect(a3bOptIn.differsFromForeground)
    }

    @Test func stripeReviewedProfilesDependOnModelType() {
        let key = EngineV2Factory.qwen4A3BStripeKey
        let reviewed = ["0", "2048", "4096", "8192"]
        for value in reviewed {
            let cell = ProviderSwitchActivationMatrix.probe(key: key, value: value)
            #expect(cell.keepsReviewedProfile, "\(value)")
            #expect(!cell.keepsReviewedProfileForQwen4ModelTypes, "\(value)")
            for modelType in ["qwen4_moe", "qwen4_moe_text"] {
                #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(
                    [key: value], modelType: modelType, injected: []), "\(value) \(modelType)")
            }
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(
                [key: value], modelType: "qwen4_exp", injected: []), "\(value)")
        }
        for value in ["1", "1024", "garbage"] {
            let cell = ProviderSwitchActivationMatrix.probe(key: key, value: value)
            #expect(cell.keepsReviewedProfile, "\(value)")
            #expect(cell.keepsReviewedProfileForQwen4ModelTypes, "\(value)")
        }
        let row = Self.byKey[key]
        #expect(row?.profileDroppedValues == reviewed)
        #expect(row?.profileDroppedValuesForQwen4ModelTypes == reviewed)
        #expect(row?.profileModelTypeDependentValues == reviewed)
        #expect(ProviderSwitchActivationMatrix.summary(Self.rows).keysWithModelTypeDependentProfile
            == Self.rows.filter { !$0.profileModelTypeDependentValues.isEmpty }.count)
    }

    @Test func specialForwardingPathsMatchTheirContracts() {
        let rowMap = ProviderSwitchActivationMatrix.probe(key: "DARKBLOOM_GEMMA4_NAX_ROW_MAP", value: "")
        #expect(rowMap.passthrough == "")
        #expect(rowMap.installedService == "")
        #expect(!rowMap.differsFromForeground)

        let stripe = EngineV2Factory.qwen4A3BStripeKey
        for value in ["0", "2048", "4096", "8192"] {
            #expect(ProviderSwitchActivationMatrix.probe(key: stripe, value: value).installedService == value)
        }
        for value in ["1", "1024", "8192 ", "garbage"] {
            #expect(ProviderSwitchActivationMatrix.probe(key: stripe, value: value).installedService == nil,
                "\(value)")
        }

        let tiers = Qwen4NetworkPolicy.tiersKey
        #expect(ProviderSwitchActivationMatrix.probe(key: tiers, value: "ultra").installedService == "ultra")
        for value in ["0", "1", "max", "garbage"] {
            #expect(ProviderSwitchActivationMatrix.probe(key: tiers, value: value).installedService == nil,
                "\(value)")
        }
        let ceiling = Qwen4NetworkPolicy.concurrencyKey
        for value in ["off", "1", "2", "4"] {
            #expect(ProviderSwitchActivationMatrix.probe(key: ceiling, value: value).installedService == value)
        }
        for value in ["0", "5", "4096", "garbage"] {
            #expect(ProviderSwitchActivationMatrix.probe(key: ceiling, value: value).installedService == nil,
                "\(value)")
        }

        let worker = AppAttestWorkerSelection.qualificationEnvironment
        #expect(ProviderSwitchActivationMatrix.probe(key: worker, value: "1").installedService == "1")
        #expect(ProviderSwitchActivationMatrix.probe(key: worker, value: "0").installedService == nil)
        let drain = GemmaOptimizationEnvironment.safeR1Key
        #expect(ProviderSwitchActivationMatrix.probe(key: drain, value: "1").installedService == "1")
        for value in ["0", "trust", "garbage"] {
            #expect(ProviderSwitchActivationMatrix.probe(key: drain, value: value).installedService == nil,
                "\(value)")
        }

        let memory = SystemMemory.availabilityEnvironmentKey
        #expect(ProviderSwitchActivationMatrix.probe(key: memory, value: "garbage").installedService == "free-only")
        #expect(ProviderSwitchActivationMatrix.probe(key: memory, value: " 1 ").installedService == "free-only")
        #expect(ProviderSwitchActivationMatrix.probe(key: memory, value: "reclaimable").installedService
            == "reclaimable")
        #expect(ProviderSwitchActivationMatrix.probe(key: memory, value: "").installedService == "free-only")
        #expect(SystemMemory.AvailabilityPolicy.resolve(nil) == .reclaimable)
        #expect(SystemMemory.AvailabilityPolicy.resolve("") == .freeOnly)

        let mixedModel = MixedPrefillPolicy.modelKey
        let mixedCell = ProviderSwitchActivationMatrix.probe(
            key: mixedModel, value: "gemma-4-26b-qat-4bit=1024")
        #expect(mixedCell.passthrough == nil)
        #expect(mixedCell.installedService == "gemma-4-26b-qat-4bit=1024")
        #expect(!mixedCell.differsFromForeground)
        for value in ["", "gemma-4-26b-qat-4bit=512", "other=1024", "gemma-4-26b-qat-4bit=1024,other=1"] {
            #expect(ProviderSwitchActivationMatrix.probe(key: mixedModel, value: value).installedService == nil,
                "\(value)")
        }
        let mixedGlobal = MixedPrefillPolicy.globalKey
        #expect(Self.byKey[mixedGlobal]?.rule == .neverForwarded)
        #expect(ProviderSwitchActivationMatrix.probe(key: mixedGlobal, value: "512").installedService == nil)

        #expect(Self.byKey["DARKBLOOM_COMPACT_FRAMING"]?.suppressedWhenInjected == true)
        #expect(Self.byKey["DARKBLOOM_GEMMA4_NAX_ROW_MAP"]?.suppressedWhenInjected == false)
        #expect(Self.byKey[SystemMemory.availabilityEnvironmentKey]?.suppressedWhenInjected == false)
        #expect(Self.byKey[MixedPrefillPolicy.modelKey]?.suppressedWhenInjected == false)
    }

    @Test func summaryTableAndJSONAreConsistent() throws {
        let rows = Self.rows
        let summary = ProviderSwitchActivationMatrix.summary(rows)
        #expect(summary.keys == rows.count)
        #expect(summary.forwardedKeys + summary.neverForwardedKeys == rows.count)
        #expect(summary.verbatimNonEmpty + summary.verbatimIncludingEmpty + summary.restoringOnly
            + summary.selectedValues + summary.canonicalized + summary.servicePlistOnly
            + summary.neverForwardedKeys == rows.count)
        #expect(summary.qwen4CatalogKeys == Qwen4KillSwitches.all.count)
        #expect(summary.gemma4CatalogKeys == Gemma4KillSwitches.all.count)
        #expect(summary.keysDroppingReviewedProfile
            == rows.filter { !$0.profileDroppedValues.isEmpty }.count)
        #expect(summary.keysWithModelTypeDependentProfile
            == rows.filter { !$0.profileModelTypeDependentValues.isEmpty }.count)
        #expect(summary.keysWithForegroundDivergence
            == rows.filter(\.hasForegroundDivergence).count)
        let markdown = ProviderSwitchActivationMatrix.markdown(rows)
        let table = ProviderSwitchActivationMatrix.textTable(rows)
        for row in rows {
            #expect(markdown.contains("`\(row.key)`"), "\(row.key)")
            #expect(table.contains(row.key), "\(row.key)")
        }
        #expect(ProviderSwitchActivationMatrix.summaryLines(summary).count == 5)
        let encoded = try JSONEncoder().encode(rows)
        let decoded = try JSONDecoder().decode([ProviderSwitchActivationMatrix.Row].self, from: encoded)
        #expect(decoded == rows)
        let summaryEncoded = try JSONEncoder().encode(summary)
        #expect(try JSONDecoder().decode(ProviderSwitchActivationMatrix.Summary.self, from: summaryEncoded)
            == summary)
    }

    @Test func emptyRestoringValuesRenderOnce() {
        let markdown = ProviderSwitchActivationMatrix.markdown(Self.rows)
        let table = ProviderSwitchActivationMatrix.textTable(Self.rows)
        #expect(!markdown.contains("\"\"\"\""))
        #expect(!table.contains(",,"))
        let rowMapMarkdown = markdown.split(separator: "\n")
            .first { $0.contains("`DARKBLOOM_GEMMA4_NAX_ROW_MAP`") }
        #expect(rowMapMarkdown?.contains("\"0\", \"(empty)\"") == true)
        let rowMapTable = table.split(separator: "\n")
            .first { $0.hasPrefix("DARKBLOOM_GEMMA4_NAX_ROW_MAP\t") }
        let columns = rowMapTable?.split(separator: "\t", omittingEmptySubsequences: false)
        #expect(columns?[3] == "0,(empty)")
        let encoderTable = table.split(separator: "\n")
            .first { $0.hasPrefix("DARKBLOOM_GEMMA4_NATIVE_ENCODER\t") }
        #expect(encoderTable?.contains("off,shadow,(empty)") == true)
        let emptyForwardedTable = table.split(separator: "\n")
            .first { $0.hasPrefix("DARKBLOOM_GEMMA4_NAX_ROW_MAP\t") }
        let rowMapColumns = emptyForwardedTable?.split(separator: "\t", omittingEmptySubsequences: false)
        #expect(rowMapColumns?.count == 10)
        #expect(rowMapColumns?.allSatisfy { !$0.isEmpty } == true)
    }

    @Test func currentEnvironmentDistinguishesInstalledAndForegroundValues() {
        let mixedModel = MixedPrefillPolicy.modelKey
        let environment = [
            "DARKBLOOM_COMPACT_FRAMING": "1",
            "DARKBLOOM_QWEN4_HC_RPT8": "1",
            SystemMemory.availabilityEnvironmentKey: "garbage",
            mixedModel: "gemma-4-26b-qat-4bit=1024",
            MixedPrefillPolicy.globalKey: "512",
            "DARKBLOOM_NOT_A_REAL_SWITCH": "1",
        ]
        let entries = ProviderSwitchActivationMatrix.currentEnvironment(environment)
        let byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
        #expect(Set(byKey.keys) == Set([
            "DARKBLOOM_COMPACT_FRAMING", "DARKBLOOM_QWEN4_HC_RPT8",
            SystemMemory.availabilityEnvironmentKey, mixedModel, MixedPrefillPolicy.globalKey,
        ]))
        #expect(byKey["DARKBLOOM_COMPACT_FRAMING"]?.status == "forwarded")
        #expect(byKey["DARKBLOOM_COMPACT_FRAMING"]?.serviceValue == "1")
        #expect(byKey["DARKBLOOM_COMPACT_FRAMING"]?.keepsReviewedProfile == true)
        #expect(byKey["DARKBLOOM_COMPACT_FRAMING"]?.keepsReviewedProfileForQwen4ModelTypes == true)
        #expect(byKey["DARKBLOOM_QWEN4_HC_RPT8"]?.status == "foreground-only")
        #expect(byKey["DARKBLOOM_QWEN4_HC_RPT8"]?.serviceValue == nil)
        #expect(byKey["DARKBLOOM_QWEN4_HC_RPT8"]?.keepsReviewedProfile == false)
        #expect(byKey["DARKBLOOM_QWEN4_HC_RPT8"]?.keepsReviewedProfileForQwen4ModelTypes == false)
        #expect(byKey[SystemMemory.availabilityEnvironmentKey]?.status == "canonicalized")
        #expect(byKey[SystemMemory.availabilityEnvironmentKey]?.serviceValue == "free-only")
        #expect(byKey[mixedModel]?.status == "foreground-only")
        #expect(byKey[mixedModel]?.serviceValue == nil)
        #expect(byKey[MixedPrefillPolicy.globalKey]?.status == "foreground-only")
        #expect(ProviderSwitchActivationMatrix.currentEnvironment(
            [mixedModel: "gemma-4-26b-qat-4bit=1024"])[0].status == "forwarded")
    }

    @Test func currentEnvironmentOmitsInjectedDefaults() {
        let key = "DARKBLOOM_GEMMA_SCHEMA_COERCION"
        let inherited = [
            key: "1",
            SDKFeatureDefaults.injectedMarkerKey: key,
            "DARKBLOOM_COMPACT_FRAMING": "1",
        ]
        let inheritedEntries = ProviderSwitchActivationMatrix.currentEnvironment(inherited)
        #expect(inheritedEntries.map(\.key) == ["DARKBLOOM_COMPACT_FRAMING"])

        let residency = Qwen4NgramResidency.environmentKey
        let projected = [
            residency: "1",
            Qwen4NgramResidency.injectedMarkerKey: "1",
            "DARKBLOOM_COMPACT_FRAMING": "1",
        ]
        let projectedEntries = ProviderSwitchActivationMatrix.currentEnvironment(projected)
        #expect(projectedEntries.map(\.key) == ["DARKBLOOM_COMPACT_FRAMING"])

        let operatorResidency = [
            residency: "1",
            "DARKBLOOM_COMPACT_FRAMING": "1",
        ]
        #expect(ProviderSwitchActivationMatrix.currentEnvironment(operatorResidency).map(\.key)
            == [residency, "DARKBLOOM_COMPACT_FRAMING"].sorted())
    }

    @Test func checkedInDocumentationDescribesEveryRuleAndCommand() throws {
        let root = Self.repository
        let doc = try String(
            contentsOf: root.appendingPathComponent("docs/reference/provider-switch-activation-matrix.md"),
            encoding: .utf8)
        for rule in ProviderSwitchActivationMatrix.Rule.allCases {
            #expect(doc.contains("`\(rule.rawValue)`"), "\(rule.rawValue)")
        }
        #expect(doc.contains("switch-matrix"))
        #expect(doc.contains("--environment"))
        #expect(doc.contains("--markdown"))
        #expect(doc.contains("exit 64"))
        #expect(doc.contains("keepsReviewedProfileForQwen4ModelTypes"))
        #expect(doc.contains("profileModelTypeDependentValues"))
        #expect(doc.contains("(empty)"))
        let configuration = try String(
            contentsOf: root.appendingPathComponent("docs/reference/configuration.md"), encoding: .utf8)
        #expect(configuration.contains("provider-switch-activation-matrix.md"))
        let cli = try String(
            contentsOf: root.appendingPathComponent("docs/provider/cli-reference.md"), encoding: .utf8)
        #expect(cli.contains("switch-matrix"))
    }
}
