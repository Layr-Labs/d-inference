import Foundation
import Testing
@testable import ProviderCore

@Suite("local boot-security posture")
struct BootSecurityTests {
    @Test("a SIP custom configuration refuses serving; the macOS version stays a warning")
    func issues() {
        let passing = BootSecuritySnapshot(macOSMajorVersion: 26, sip: .enabled)
        #expect(passing.issues.isEmpty)
        #expect(passing.servingRefusals.isEmpty)
        #expect(passing.macOSVerdict == .pass)
        #expect(passing.sipVerdict == .pass)

        let refused = BootSecuritySnapshot(
            macOSMajorVersion: 25,
            sip: .enabledWithCustomConfiguration(disabledProtections: ["Kext Signing"])
        )
        #expect(refused.servingRefusals.map(\.name) == ["System Integrity Protection (SIP)"])
        #expect(refused.issues.map(\.name) == ["System Integrity Protection (SIP)", "macOS"])
        #expect(refused.sipVerdict == .fail)
        #expect(refused.issues[0].fix.contains("csrutil enable"))
        #expect(refused.issues[1].fix.contains("Software Update"))
        #expect(refused.sip.summary.contains("Kext Signing"))
    }

    @Test("an unreadable SIP status refuses serving and stays telemetry-safe")
    func unavailableSIP() {
        let snapshot = BootSecuritySnapshot(
            macOSMajorVersion: 26,
            sip: .unavailable(reason: "csrutil failed")
        )
        #expect(snapshot.sipVerdict == .fail)
        #expect(snapshot.sip.telemetryValue == "unavailable")
        #expect(snapshot.issues.first?.detail.contains("csrutil failed") == true)
        #expect(snapshot.issues.first?.fix.contains("darkbloom doctor") == true)
        #expect(snapshot.issues.first?.fix.contains("csrutil enable") == false)
    }

    private static func posture(_ bootSecurity: BootSecuritySnapshot, bundleSignatureValid: Bool) -> SecurityPosture {
        SecurityPosture(
            sipEnabled: bootSecurity.sipAtDefault, rdmaDisabled: true, secureBootEnabled: true,
            authenticatedRootEnabled: true, hardenedRuntimeEnabled: true, antiDebugEnabled: true,
            coreDumpsDisabled: true, envScrubbed: true, bundleSignatureValid: bundleSignatureValid,
            binaryHash: String(repeating: "a", count: 64), bootSecurity: bootSecurity)
    }

    @Test("a failed bundle signature refuses serving in a release build, after the boot refusals")
    func bundleSignatureRefusal() {
        let passing = BootSecuritySnapshot(macOSMajorVersion: 26, sip: .enabled)
        let invalid = Self.posture(passing, bundleSignatureValid: false)
        #expect(invalid.servingRefusals(enforced: true).map(\.kind) == [.bundleSignature])
        #expect(ProviderLoop.bootSecurityHold(invalid, enforced: true).map(\.kind.rawValue) == ["bundle_signature"])
        let refusal = invalid.servingRefusals(enforced: true)[0]
        #expect(refusal.name == "App bundle signature")
        #expect(refusal.fix.contains("install.sh"))
        #expect(BootSecurityIssue.Kind(rawValue: "bundle_signature") == .bundleSignature)

        let refusedBoot = BootSecuritySnapshot(macOSMajorVersion: 26, sip: .disabled)
        #expect(Self.posture(refusedBoot, bundleSignatureValid: false).servingRefusals(enforced: true).map(\.kind)
                == [.sip, .bundleSignature])
        // The boot snapshot alone (what `doctor` and `status` read) never carries it.
        #expect(!passing.servingRefusals.contains { $0.kind == .bundleSignature })
    }

    @Test("a valid bundle signature, or a debug build, adds no refusal")
    func bundleSignatureNoRefusal() {
        let passing = BootSecuritySnapshot(macOSMajorVersion: 26, sip: .enabled)
        #expect(Self.posture(passing, bundleSignatureValid: true).servingRefusals(enforced: true).isEmpty)
        #expect(Self.posture(passing, bundleSignatureValid: false).servingRefusals(enforced: false).isEmpty)
        #expect(ProviderLoop.bootSecurityHold(Self.posture(passing, bundleSignatureValid: false), enforced: false).isEmpty)
        #expect(ProviderLoop.bootSecurityHold(nil, enforced: true).isEmpty)
        #if DEBUG
        #expect(Self.posture(passing, bundleSignatureValid: false).servingRefusals().isEmpty)
        #endif
    }

    @Test("the registration reports the bundle signature, and omits it when unread")
    func bundleSignatureReported() throws {
        let passing = BootSecuritySnapshot(macOSMajorVersion: 26, sip: .enabled)
        func reported(_ posture: SecurityPosture?) throws -> [String: Any] {
            let capabilities = ProviderLoop.registrationPrivacyCapabilities(posture, servingVolume: .serve)
            return try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(capabilities)) as? [String: Any])
        }
        #expect(try reported(Self.posture(passing, bundleSignatureValid: true))["bundle_signature"] as? Bool == true)
        #expect(try reported(Self.posture(passing, bundleSignatureValid: false))["bundle_signature"] as? Bool == false)
        #expect(try reported(nil).keys.contains("bundle_signature") == false)
        // A report without it, as an older provider sends, still decodes.
        let older = try JSONDecoder().decode(PrivacyCapabilities.self, from: Data(
            #"{"text_backend_inprocess":true,"text_proxy_disabled":true,"sip_enabled":true,"anti_debug_enabled":true,"core_dumps_disabled":true,"env_scrubbed":true}"#.utf8))
        #expect(older.bundleSignature == nil)
    }
}
