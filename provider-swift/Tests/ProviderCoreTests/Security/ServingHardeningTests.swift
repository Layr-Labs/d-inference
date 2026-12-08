import DarkbloomProcessHardening
import Foundation
import Testing
@testable import ProviderCore

/// A release build serves the network only from a process the kernel reports
/// as protected from other processes on the Mac: Apple's platform
/// restrictions, no exception handler from its launcher that is not
/// identity-protected, and clean `ProcessIntegrity` facts. Unread facts refuse.
@Suite("Serving hardening")
struct ServingHardeningTests {
    /// As a launchd job of a Developer ID release reads on macOS 27: V2, only
    /// the system's identity-protected handler, hardened runtime, slid, never
    /// touched by another process.
    static let good = ProcessIntegrity.Reading(developerMode: true, traced: false, translated: false,
                                               codeSigningStatus: 0x2201_1311, slide: 0x40_0000,
                                               externalModifications: 0)
    static let hardened = ServingHardening(ipcPolicy: 0x303, inheritedExposingHandler: false, integrity: good)

    @Test func aHardenedProcessHasNoIssues() {
        #expect(Self.hardened.isHardened)
        #expect(Self.hardened.issues.isEmpty)
        #expect(Self.hardened.platformRestrictionsSummary.contains("kernel level V2"))
        #expect(Self.good.problems.isEmpty)
    }

    @Test(arguments: [UInt32?.none, 0x0103, 0x0343, 0x0003])
    func platformRestrictionsMustApply(policy: UInt32?) {
        var hardening = Self.hardened
        hardening.ipcPolicy = policy
        #expect(hardening.issues.map(\.kind) == [.platformRestrictions])
        if policy == nil { #expect(hardening.platformRestrictionsSummary.contains("26.4")) }
    }

    @Test func aLauncherHandlerThatExposesTheProcessRefuses() {
        for exposing in [true, nil] as [Bool?] {
            var hardening = Self.hardened
            hardening.inheritedExposingHandler = exposing
            #expect(hardening.issues.map(\.kind) == [.processIntegrity])
            #expect(hardening.issues.first?.detail.contains("exception handler") == true)
        }
    }

    @Test func everyIntegrityFactCountsAndUnreadFails() {
        func problems(_ change: (inout ProcessIntegrity.Reading) -> Void) -> [ProcessIntegrity.Problem] {
            var reading = Self.good
            change(&reading)
            return reading.problems
        }
        #expect(problems { $0.traced = true } == [.traced])
        #expect(problems { $0.translated = true } == [.translated])
        #expect(problems { $0.codeSigningStatus = 0x2202_0201 } == [.notHardened]) // linker-signed, no runtime
        #expect(problems { $0.codeSigningStatus = 0x2201_1315 } == [.debuggable]) // CS_GET_TASK_ALLOW
        #expect(problems { $0.codeSigningStatus = 0x3201_1311 } == [.debuggable]) // CS_DEBUGGED
        #expect(problems { $0.slide = 0 } == [.noASLR])
        #expect(problems { $0.slide = nil } == [.noASLR])
        #expect(problems { $0.externalModifications = 1 } == [.externallyModified])
        #expect(problems { $0.developerMode = false } == [])
        #expect(Set(ProcessIntegrity.Reading().problems)
            == [.traced, .translated, .notHardened, .noASLR, .externallyModified])
    }

    @Test func releaseBuildsRefuseAndLocalBuildsOnlyAdvise() {
        var weak = Self.hardened
        weak.ipcPolicy = 0x103
        weak.integrity.externalModifications = 2
        let release = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, hardening: weak, hardeningEnforced: true)
        #expect(release.servingRefusals.map(\.kind) == [.platformRestrictions, .processIntegrity])
        let unread = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, hardeningEnforced: true)
        #expect(unread.servingRefusals.map(\.kind) == [.platformRestrictions, .processIntegrity])
        let local = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, hardening: weak, hardeningEnforced: false)
        #expect(local.servingRefusals.isEmpty)
        #expect(local.issues.map(\.kind).contains(.platformRestrictions))
        let localUnread = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, hardeningEnforced: false)
        #expect(localUnread.issues.isEmpty)
        let fine = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, hardening: Self.hardened, hardeningEnforced: true)
        #expect(fine.servingRefusals.isEmpty)
    }

    @Test func theRegistrationReportsTheFacts() throws {
        let snapshot = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, hardening: Self.hardened, hardeningEnforced: true)
        let capabilities = PrivacyCapabilities(textBackendInprocess: true, textProxyDisabled: true, sipEnabled: true,
                                               antiDebugEnabled: true, coreDumpsDisabled: true, envScrubbed: true)
            .reportingBootSecurity(snapshot)
        #expect(capabilities.ipcPolicy == 0x303)
        #expect(capabilities.platformRestrictions == true)
        #expect(capabilities.processIntegrity == true)
        #expect(capabilities.developerMode == true)
        let json = try #require(String(data: JSONEncoder().encode(capabilities), encoding: .utf8))
        for key in ["\"ipc_policy\":771", "\"platform_restrictions\":true", "\"process_integrity\":true", "\"developer_mode\":true"] {
            #expect(json.contains(key), "\(key)")
        }
        let without = PrivacyCapabilities(textBackendInprocess: true, textProxyDisabled: true, sipEnabled: true,
                                          antiDebugEnabled: true, coreDumpsDisabled: true, envScrubbed: true)
            .reportingBootSecurity(BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled))
        let bare = try #require(String(data: JSONEncoder().encode(without), encoding: .utf8))
        #expect(!bare.contains("ipc_policy") && !bare.contains("process_integrity"))
    }

    @Test func theTripwireStopsOnlyEnforcedBuildsAndFailsClosed() {
        #expect(ServingTripwire.check(enforced: false, externalModifications: { 5 }, traced: { true }) == nil)
        #expect(ServingTripwire.check(enforced: true, externalModifications: { 0 }, traced: { false }) == nil)
        #expect(ServingTripwire.check(enforced: true, externalModifications: { 1 }, traced: { false }) == .externallyModified)
        #expect(ServingTripwire.check(enforced: true, externalModifications: { nil }, traced: { false }) == .externallyModified)
        #expect(ServingTripwire.check(enforced: true, externalModifications: { 0 }, traced: { true }) == .traced)
        #expect(ServingTripwire.check(enforced: true, externalModifications: { 0 }, traced: { nil }) == .traced)
    }

    /// Only identity-protected behaviours avoid sending ports, whatever the
    /// option bits; `EXCEPTION_STATE` carries none but its reply sets the
    /// registers.
    @Test func onlyIdentityProtectedHandlersPass() {
        let passes: [UInt32] = [4, 5, 0x8000_0004, 0xA000_0004, 0xE000_0005]
        let fails: [UInt32] = [1, 2, 3, 0x8000_0001, 0x8000_0002, 0x8000_0003, 0xA000_0003]
        for behavior in passes {
            #expect(InheritedExceptionPorts.isIdentityProtected(exception_behavior_t(bitPattern: behavior)))
        }
        for behavior in fails {
            #expect(!InheritedExceptionPorts.isIdentityProtected(exception_behavior_t(bitPattern: behavior)))
        }
        #expect(InheritedExceptionPorts.Handlers(task: 0x2800, thread: 0).exposesProcess == false)
        #expect(InheritedExceptionPorts.Handlers(task: 0x2802, thread: 0, exposingTask: 0x2).exposesProcess)
    }

    /// A handler whose reply sets the registers exposes every type it handles
    /// except a corpse notification, whose state the kernel never applies;
    /// one that is sent ports exposes every type; `EXCEPTION_IDENTITY_PROTECTED`
    /// exposes none.
    @Test func stateSettingHandlersExposeAllButCorpseNotification() {
        let corpse = exception_mask_t(EXC_MASK_CORPSE_NOTIFY)
        let badAccess = exception_mask_t(EXC_MASK_BAD_ACCESS)
        let guardMask = exception_mask_t(EXC_MASK_GUARD)
        func exposing(_ mask: exception_mask_t, _ behavior: UInt32) -> exception_mask_t {
            InheritedExceptionPorts.exposingTypes(mask, behavior: exception_behavior_t(bitPattern: behavior))
        }
        // EXCEPTION_STATE_IDENTITY_PROTECTED, with and without option bits.
        for behavior: UInt32 in [5, 0x8000_0005, 0xE000_0005] {
            #expect(exposing(corpse, behavior) == 0)
            #expect(exposing(badAccess | corpse, behavior) == badAccess)
            #expect(exposing(guardMask, behavior) == guardMask)
        }
        // EXCEPTION_IDENTITY_PROTECTED: neither ports nor registers.
        #expect(exposing(badAccess | guardMask | corpse, 0x8000_0004) == 0)
        // Ports, or registers without identity protection: every type.
        for behavior: UInt32 in [1, 2, 3, 0x8000_0001, 0x8000_0002, 0x8000_0003] {
            #expect(exposing(badAccess | corpse, behavior) == badAccess | corpse)
        }
        #expect(InheritedExceptionPorts.setsThreadState(exception_behavior_t(bitPattern: 0x8000_0005)))
        #expect(!InheritedExceptionPorts.setsThreadState(exception_behavior_t(bitPattern: 0x8000_0004)))
        #expect(!InheritedExceptionPorts.setsThreadState(exception_behavior_t(bitPattern: 1)))
    }
}
