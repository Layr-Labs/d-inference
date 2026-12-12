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

    private static func snapshot(_ secureBoot: SecureBootPolicy, authenticatedRoot: Bool?,
                                 refusesUnread: Bool) -> BootSecuritySnapshot {
        BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                             secureBoot: secureBoot, secureBootReadFailure: .timedOut, secureBootReadAttempts: 3,
                             authenticatedRoot: authenticatedRoot, refusesUnread: refusesUnread)
    }

    @Test("a release build refuses an unread Secure Boot policy or authenticated root, each with its own kind and remedy")
    func unreadRefusesInARelease() throws {
        let secureBoot = Self.snapshot(.unknown, authenticatedRoot: true, refusesUnread: true)
        let refusal = try #require(secureBoot.servingRefusals.first)
        #expect(secureBoot.servingRefusals.map(\.kind) == [.secureBootUnread])
        #expect(secureBoot.issues.map(\.kind) == [.secureBootUnread])
        #expect(secureBoot.secureBootVerdict == .fail)
        #expect(refusal.name == "Secure Boot (unread)")
        #expect(refusal.detail == "could not be read (`system_profiler SPiBridgeDataType`: no answer in time, 3 tries); "
                + "Darkbloom serves only when it can be read")
        #expect(refusal.fix == "Run `\(BuildEnvironment.current.cliName) doctor`; once it reads Secure Boot, run "
                + "`\(BuildEnvironment.current.cliName) restart`. If it still can't be read, restart the Mac.")

        let root = Self.snapshot(.full, authenticatedRoot: nil, refusesUnread: true)
        let rootRefusal = try #require(root.servingRefusals.first)
        #expect(root.servingRefusals.map(\.kind) == [.authenticatedRootUnread])
        #expect(root.authenticatedRootVerdict == .fail)
        #expect(rootRefusal.name == "Authenticated root (unread)")
        #expect(rootRefusal.detail == "could not be read (the kernel's SIP value, `csrutil authenticated-root status`); "
                + "Darkbloom serves only when it can be read")
        #expect(rootRefusal.fix.contains("once it reads authenticated root"))

        #expect(Self.snapshot(.unknown, authenticatedRoot: nil, refusesUnread: true).servingRefusals.map(\.kind)
                == [.secureBootUnread, .authenticatedRootUnread])
        // A later reading keeps the build's judgment: still unread refuses, read decides.
        #expect(secureBoot.rereadingSecureBoot(SecureBootReading(failure: .exitStatus)).servingRefusals.map(\.kind)
                == [.secureBootUnread])
        #expect(secureBoot.rereadingSecureBoot(SecureBootReading(policy: .full)).servingRefusals.isEmpty)
        #expect(secureBoot.rereadingSecureBoot(SecureBootReading(policy: .reduced)).servingRefusals.map(\.kind) == [.secureBoot])
    }

    @Test("a debug build only warns for an unread Secure Boot policy or authenticated root")
    func unreadWarnsInADebugBuild() {
        for (secureBoot, root) in [(SecureBootPolicy.unknown, Optional(true)), (.full, nil), (.unknown, nil)] {
            let snapshot = Self.snapshot(secureBoot, authenticatedRoot: root, refusesUnread: false)
            #expect(snapshot.servingRefusals.isEmpty, "\(secureBoot), \(String(describing: root))")
            #expect(snapshot.issues.isEmpty)
            #expect(!snapshot.secureBootSummary.contains("serves only") && !snapshot.authenticatedRootSummary.contains("serves only"))
        }
        #expect(Self.snapshot(.unknown, authenticatedRoot: true, refusesUnread: false).secureBootVerdict == .warn)
        #expect(Self.snapshot(.full, authenticatedRoot: nil, refusesUnread: false).authenticatedRootVerdict == .warn)
        // Without the argument, the build decides.
        #expect(BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled).refusesUnread == ServiceLaunchCheck.enforcedInThisBuild)
    }

    @Test("settings that were read decide the same way in either build")
    func readSettingsAreUnchanged() {
        for refusesUnread in [true, false] {
            func kinds(_ secureBoot: SecureBootPolicy, _ root: Bool) -> [BootSecurityIssue.Kind] {
                Self.snapshot(secureBoot, authenticatedRoot: root, refusesUnread: refusesUnread).servingRefusals.map(\.kind)
            }
            #expect(kinds(.full, true) == [])
            #expect(kinds(.reduced, true) == [.secureBoot])
            #expect(kinds(.permissive, true) == [.secureBoot])
            #expect(kinds(.full, false) == [.authenticatedRoot])
            #expect(kinds(.permissive, false) == [.secureBoot, .authenticatedRoot])
            let passing = Self.snapshot(.full, authenticatedRoot: true, refusesUnread: refusesUnread)
            #expect(passing.secureBootVerdict == .pass && passing.authenticatedRootVerdict == .pass)
            #expect(passing.secureBootSummary == "Full Security" && passing.authenticatedRootSummary == "enabled")
            let reduced = Self.snapshot(.reduced, authenticatedRoot: false, refusesUnread: refusesUnread)
            #expect(reduced.secureBootVerdict == .fail && reduced.authenticatedRootVerdict == .fail)
            #expect(reduced.servingRefusals.first?.fix.contains("Startup Security Utility") == true)
        }
    }

    @Test("an unread setting and a sandbox say Darkbloom can't verify the boot settings; a setting that is off doesn't")
    func unverifiedKinds() {
        #expect(BootSecurityIssue.Kind.secureBootUnread.rawValue == "secure_boot_unread")
        #expect(BootSecurityIssue.Kind.authenticatedRootUnread.rawValue == "authenticated_root_unread")
        #expect(BootSecurityIssue.Kind.processSandboxUnread.rawValue == "process_sandbox_unread")
        let unverified: [BootSecurityIssue.Kind] = [.processSandbox, .processSandboxUnread, .secureBootUnread, .authenticatedRootUnread]
        let off: [BootSecurityIssue.Kind] = [.sip, .secureBoot, .authenticatedRoot, .macOS, .bundleSignature, .metalCapture]
        #expect(unverified.allSatisfy { $0.isUnverified })
        #expect(!off.contains { $0.isUnverified })
    }

    private static func posture(_ bootSecurity: BootSecuritySnapshot, bundleSignatureValid: Bool) -> SecurityPosture {
        SecurityPosture(
            sipEnabled: bootSecurity.sipAtDefault, rdmaDisabled: true, secureBootEnabled: true,
            authenticatedRootEnabled: true, hardenedRuntimeEnabled: true, antiDebugEnabled: true,
            coreDumpsDisabled: true, envScrubbed: true, bundleSignatureValid: bundleSignatureValid,
            binaryHash: String(repeating: "a", count: 64), bootSecurity: bootSecurity)
    }

    @Test func aMetalCaptureViolationRefusesReleaseServingAndSurvivesSecureBootReread() throws {
        let boot = BootSecuritySnapshot(macOSMajorVersion: 26, sip: .enabled,
                                       refusesUnread: false, hardeningEnforced: false)
        var posture = Self.posture(boot, bundleSignatureValid: true)
        posture.metalCaptureViolation = "a Metal capture library is loaded"
        let reread = posture.rereadingSecureBoot(.init(policy: .full, attempts: 1))
        #expect(reread.metalCaptureViolation == posture.metalCaptureViolation)
        #expect(reread.servingRefusals(enforced: false).isEmpty)
        let refusals = ProviderLoop.bootSecurityHold(reread, enforced: true)
        #expect(refusals.map(\.kind.rawValue) == ["metal_capture"])
        let refusal = try #require(refusals.first)
        #expect(refusal.detail == posture.metalCaptureViolation)
        #expect(refusal.name == "Metal capture")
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
