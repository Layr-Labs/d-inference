import Foundation
import Testing
@testable import ProviderCore

/// A setting the release makes by itself is only safe if its emergency off
/// arrives. A serving start first removes every value the service would not
/// forward (`ServingProcessEnvironment.scrubAtLaunch`) and then fills in its
/// own (`SDKFeatureDefaults.apply`), so an off value no rule lets through is
/// replaced by the release's value and changes nothing. These tests run both
/// steps, for a start from a terminal and for the installed service.
@Suite struct ReleaseSettingWayBackTests {
    static let ultra = "Apple M5 Ultra"
    static let alone = [
        "/bin/darkbloom", "start", "--foreground", "--model", Qwen4ModelIdentity.qwen4MoERegistryModelID,
    ]
    static let beside = alone + ["--model", "gemma-4-26b-qat-4bit"]

    /// What the SDK reads on an M5 Ultra after a start with the operator's values.
    static func started(
        _ operatorValues: [String: String], installed: Bool, arguments: [String]
    ) -> (process: [String: String], slot: [String: String]) {
        var held = installed
            ? LaunchAgent.passthroughEnvironment(from: operatorValues, injected: [], qwen4ResidencyProjected: false)
            : operatorValues
        let variables = ServingProcessEnvironment.Variables(
            read: { held }, unset: { held[$0] = nil }, set: { held[$0] = $1 })
        _ = ServingProcessEnvironment.scrubAtLaunch(variables, injected: [], qwen4ResidencyProjected: false)
        let profile = SDKFeatureDefaults.shippingProfile(
            arguments: arguments, environment: held, saved: { .init() }, unprovenFlashNextLoads: false,
            servesOtherQwen4: { _ in false }, device: { (ultra, "applegpu_g17d") })
        let plan = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: ultra),
            shippingProfile: profile?.settings ?? [:], environment: held)
        let slot = profile.map { SDKFeatureDefaults.applied($0, changes: plan, environment: held).profile.slotSettings }
        held.merge(plan.set) { _, set in set }
        for key in plan.unset { held[key] = nil }
        return (held, slot ?? [:])
    }

    /// Whether an operator's `value` is what the SDK reads after both kinds of
    /// start, with the A3B served alone and beside another model.
    static func arrives(_ key: String, _ value: String, as read: String? = nil) -> Bool {
        [alone, beside].allSatisfy { arguments in
            [false, true].allSatisfy { installed in
                let start = started([key: value], installed: installed, arguments: arguments)
                return start.process[key] == read ?? value && start.slot[key] == nil
            }
        }
    }

    @Test func theReleaseMakesItsSettingsWhereTheOperatorMadeNone() {
        for installed in [false, true] {
            let start = Self.started([:], installed: installed, arguments: Self.alone)
            for setting in SDKFeatureDefaults.qwen4A3BUltraSettings {
                #expect(start.process[setting.key] == setting.value, "\(setting.key)")
            }
            for key in SDKFeatureDefaults.chipScopedOnByDefault(chipName: Self.ultra) {
                #expect(start.process[key]?.isEmpty == false, "\(key)")
            }
        }
    }

    @Test func everyProfileSettingsWayBackArrives() {
        let lost = SDKFeatureDefaults.qwen4A3BUltraSettings.filter { !Self.arrives($0.key, $0.rollback) }
        #expect(lost.isEmpty, """
            the way back of a profile setting is dropped at start, so an emergency off does nothing; forward it in \
            LaunchAgentForwardingRegistry: \(lost.map { "\($0.key)=\($0.rollback)" })
            """)
    }

    /// `0` is off for every setting that has an off, also where the way back is another value.
    @Test func zeroTurnsEveryProfileSettingOff() {
        for setting in SDKFeatureDefaults.qwen4A3BUltraSettings {
            // One that only pins what the SDK does anyway has no off: the start names its `0` as left out.
            if setting.value == setting.rollback, setting.rollback != "0",
               LaunchAgentForwardingRegistry.shippingProfileRules[setting.key] != nil {
                #expect(ServingProcessEnvironment.ignoredSettings(
                    in: [setting.key: "0"], injected: [], qwen4ResidencyProjected: false) == [setting.key])
                #expect(LaunchAgentForwardingRegistry.allowedValues(setting.key) == setting.rollback)
                #expect(!SDKFeatureDefaults.fasterIn0113.contains(setting.key), "\(setting.key) has no off")
                continue
            }
            let off = LaunchAgentForwardingRegistry.zeroStandsFor[setting.key] ?? "0"
            #expect(off == "0" || off == setting.rollback, "\(setting.key)")
            #expect(Self.arrives(setting.key, "0", as: off), "\(setting.key)=0")
            // A new part never uses `0` to say on: it would have no plain off.
            if SDKFeatureDefaults.fasterIn0113.contains(setting.key) {
                #expect(setting.value != "0" && setting.value != off, "\(setting.key)")
            }
        }
    }

    @Test func zeroTurnsEveryOtherDefaultOff() {
        let lost = SDKFeatureDefaults.chipScopedOnByDefault(chipName: Self.ultra).filter { !Self.arrives($0, "0") }
        #expect(lost.isEmpty, "on by default on this chip, and an operator's 0 is dropped at start: \(lost.sorted())")
    }

    /// The case behind this suite: a value no rule knows is dropped, and the release's own takes its place.
    @Test func aValueNoRuleKnowsIsReplacedByTheReleases() {
        let key = "DARKBLOOM_QWEN4_MTP_COHORT_SECOND_DRAFT"
        #expect(!Self.arrives(key, "0.65,0.65"))
        #expect(Self.started([key: "0.65,0.65"], installed: false, arguments: Self.alone).process[key] == "0.65,0")
    }

    @Test func aStartNamesWhatItIgnoredAndWhatItTakes() {
        let second = "DARKBLOOM_QWEN4_MTP_COHORT_SECOND_DRAFT", width = "DARKBLOOM_QWEN4_QSA_ROWS_WIDE_BN"
        let given = [second: "0.65,0.65", width: "0", "DARKBLOOM_QWEN4_JOINT_KV": "0", "SOME_OTHER_VARIABLE": "x"]
        let ignored = ServingProcessEnvironment.ignoredSettings(in: given, injected: [], qwen4ResidencyProjected: false)
        #expect(ignored == [second])
        #expect(ServingProcessEnvironment.ignoredLine(ignored)
            == "Ignored, because this version does not take the value set: \(second) (takes 0)")
        #expect(ServingProcessEnvironment.ignoredLine([]) == nil)
        #expect(LaunchAgentForwardingRegistry.allowedValues(width) == "0 or 32")
        #expect(LaunchAgentForwardingRegistry.allowedValues("DARKBLOOM_QWEN4_CHECK_BATCH") == "1 to 64")
    }

    // MARK: - The one emergency off

    static let back = [SDKFeatureDefaults.faster0113Key: "0"]

    /// The Qwen4-35B-A3B settings 0.11.2 made on an M5 Ultra.
    static func profile0112() throws -> [String: String] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/profile-0.11.2.txt")
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ") }
        return Dictionary(uniqueKeysWithValues: rows.map { (String($0[0]), String($0[1])) })
    }

    /// Every setting 0.11.2 did not make goes back, and the others stay. A new
    /// part that is missing from `fasterIn0113` fails here.
    @Test func theEmergencyOffLeavesTheSettingsOf0112() throws {
        let before = try Self.profile0112()
        #expect(before.count == 89)
        for installed in [false, true] {
            let start = Self.started(Self.back, installed: installed, arguments: Self.alone)
            #expect(start.process[SDKFeatureDefaults.faster0113Key] == "0")
            for setting in SDKFeatureDefaults.qwen4A3BUltraSettings {
                #expect(start.process[setting.key] == before[setting.key] ?? setting.rollback, "\(setting.key)")
            }
            for key in SDKFeatureDefaults.chipScopedOnByDefault(chipName: Self.ultra) {
                #expect((start.process[key] == nil) == SDKFeatureDefaults.fasterIn0113.contains(key), "\(key)")
            }
        }
        let made = Set(SDKFeatureDefaults.qwen4A3BUltraSettings.map(\.key))
            .union(SDKFeatureDefaults.chipScopedOnByDefault(chipName: Self.ultra))
        #expect(SDKFeatureDefaults.fasterIn0113.isSubset(of: made), "names a setting this release does not make")
        #expect(SDKFeatureDefaults.fasterIn0113.isDisjoint(with: before.keys))
    }

    /// Gemma 4's constant round costs: on by themselves, off with the emergency off, and an operator's own numbers win over
    /// it, for a start from a terminal and for the installed service, alone and beside another model.
    @Test func theEmergencyOffTurnsGemmasRoundCostsOffUnlessTheOperatorSetsThem() {
        let key = SDKFeatureDefaults.gemmaRoundCosts
        for arguments in [Self.alone, Self.beside] {
            for installed in [false, true] {
                func value(_ operatorValues: [String: String]) -> String? {
                    Self.started(operatorValues, installed: installed, arguments: arguments).process[key]
                }
                #expect(value([:]) == "1.60,1.94")
                #expect(value(Self.back) == nil)
                #expect(value(Self.back.merging([key: "1.60,1.94"]) { $1 }) == "1.60,1.94")
                #expect(value(Self.back.merging([key: "1.5,1.8"]) { $1 }) == "1.5,1.8")
                #expect(value([key: "0"]) == "0")
            }
        }
    }

    /// Beside other models and on an M5 Max too; the settings of a slot stay what they were.
    @Test func theEmergencyOffReachesEveryStart() {
        let normal = Self.started([:], installed: true, arguments: Self.beside)
        let back = Self.started(Self.back, installed: true, arguments: Self.beside)
        #expect(back.slot == normal.slot && !back.slot.isEmpty)
        for key in SDKFeatureDefaults.fasterIn0113 where normal.process[key] != nil {
            #expect(back.process[key] == SDKFeatureDefaults.shippingSettings[key]?.rollback, "\(key)")
        }
        let max = SDKFeatureDefaults.puttingBack(SDKFeatureDefaults.m5MaxSettings, in: Self.back)
        #expect(max.count == SDKFeatureDefaults.m5MaxSettings.count)
        for (key, value) in SDKFeatureDefaults.m5MaxSettings {
            let off = SDKFeatureDefaults.fasterIn0113.contains(key)
            #expect(max[key] == (off ? SDKFeatureDefaults.shippingSettings[key]?.rollback : value), "\(key)")
        }
    }

    @Test func theStartNamesWhatTheEmergencyOffTurnedOff() throws {
        let applied = SDKFeatureDefaults.AppliedShippingProfile(
            name: "", model: "", settings: ["DARKBLOOM_QWEN4_JOINT_KV": "0", "DARKBLOOM_QWEN4_BLOCK_AHEAD": "1"])
        let line = SDKFeatureDefaults.backTo0112Line(environment: Self.back, profile: applied, onByDefault: [])
        #expect(line == "DARKBLOOM_FASTER_0113=0: 1 speed settings of 0.11.3 are off (DARKBLOOM_QWEN4_JOINT_KV)")
        for value in ["1", "", "off"] {
            let environment = [SDKFeatureDefaults.faster0113Key: value]
            #expect(SDKFeatureDefaults.backTo0112Line(
                environment: environment, profile: applied, onByDefault: []) == nil)
            #expect(SDKFeatureDefaults.puttingBack(["DARKBLOOM_QWEN4_JOINT_KV": "1"], in: environment)
                == ["DARKBLOOM_QWEN4_JOINT_KV": "1"])
        }
    }
}
