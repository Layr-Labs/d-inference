import DarkbloomProcessHardening
import Foundation
import Testing
@testable import ProviderCore

/// The startup record (`ProcessStartupHardening.record`) from fixed readings:
/// the serving gate's facts beside the handler masks, keys sorted so that the
/// substring matches of `scripts/check-platform-restrictions.sh`, the worker's
/// `Tests/StartupChecks/run.sh` and `abort-after-startup.c` still hold.
@Suite("Startup record")
struct StartupRecordTests {
    /// A launchd job of a signed release: only the system's corpse-notification
    /// handler at launch, none left, V2, no integrity problem. The same string is
    /// `GOOD_RECORD` in `scripts/test-provider-signing-validation.py`.
    static let launchdJob = ProcessStartupHardening.Outcome(
        inherited: InheritedExceptionPorts.Handlers(task: exception_mask_t(EXC_MASK_CORPSE_NOTIFY), thread: 0),
        remaining: InheritedExceptionPorts.Handlers(task: 0, thread: 0), removalAccepted: true, ipcPolicy: 0x303)
    static let goodRecord = #"{"applied":true,"clean":true,"inherited_exposing_task":0,"inherited_exposing_thread":0,"#
        + #""inherited_task":8192,"inherited_thread":0,"ipc_policy":771,"ipc_policy_relaxed":false,"#
        + #""ipc_policy_version":2,"platform_restrictions":true,"process_integrity_problems":[],"#
        + #""remaining_task":0,"remaining_thread":0}"#

    static func record(_ outcome: ProcessStartupHardening.Outcome?,
                       integrity: ProcessIntegrity.Reading = ServingHardeningTests.good) -> String {
        ProcessStartupHardening.record(outcome: outcome, now: outcome?.remaining, ipcPolicy: outcome?.ipcPolicy,
                                       integrity: integrity)
    }

    @Test func aCleanLaunchdJobRecordsEveryFactInOrder() {
        let record = Self.record(Self.launchdJob)
        #expect(record == Self.goodRecord)
        // run.sh and abort-after-startup.c.
        #expect(record.contains(#""applied":true,"clean":true"#))
        #expect(record.contains(#""remaining_task":0,"remaining_thread":0"#))
        #expect(record.contains(#""inherited_task":8192"#))
        // check-platform-restrictions.sh --signed.
        #expect(record.contains(#""inherited_exposing_task":0,"inherited_exposing_thread":0,"inherited_task":"#))
        #expect(record.contains(#""process_integrity_problems":[]"#))
    }

    @Test func integrityProblemsAreListedByRawValue() {
        let record = Self.record(Self.launchdJob, integrity: ProcessIntegrity.Reading())
        #expect(record.contains(#""process_integrity_problems":["traced","translated","not_hardened","no_aslr","externally_modified"]"#))
        var debugged = ServingHardeningTests.good
        debugged.codeSigningStatus = 0x3201_1311
        #expect(Self.record(Self.launchdJob, integrity: debugged).contains(#""process_integrity_problems":["debuggable"]"#))
    }

    @Test func anExposingHandlerAtLaunchIsRecorded() {
        let launched = ProcessStartupHardening.Outcome(
            inherited: InheritedExceptionPorts.Handlers(task: 0x2002, thread: 0, exposingTask: 0x2),
            remaining: InheritedExceptionPorts.Handlers(task: 0, thread: 0), removalAccepted: true, ipcPolicy: 0x303)
        #expect(Self.record(launched).contains(#""inherited_exposing_task":2,"inherited_exposing_thread":0,"#))
    }

    /// Without `applyAtLaunch()` nothing says which handlers the process
    /// started with: the keys are absent, which the signed check refuses.
    @Test func unreadHandlersLeaveTheirKeysOut() {
        let record = Self.record(nil)
        #expect(record.hasPrefix(#"{"applied":false,"clean":false,"platform_restrictions":false,"#))
        #expect(!record.contains("inherited_"))
        #expect(!record.contains("ipc_policy"))
        #expect(record.contains(#""process_integrity_problems":[]"#))
    }
}

/// The handler and integrity facts the serving CLI and the cluster worker share.
@Suite("Process serving gate")
struct ProcessServingGateTests {
    @Test func theReleaseTeamIsTheSignedReleaseTeam() {
        #expect(ProcessServingGate.releaseTeam == SignedReleaseIdentity.teamID)
        #expect(ProcessServingGate.enforced(teamIdentifier: SignedReleaseIdentity.teamID))
        #expect(!ProcessServingGate.enforced(teamIdentifier: nil, releaseBuild: false))
        #expect(ProcessServingGate.enforced(teamIdentifier: nil, releaseBuild: true))
        #expect(ProcessServingGate.enforced(teamIdentifier: "ABCDE12345", releaseBuild: true))
    }

    /// Whether a refusal stops the process is the caller's: a release build of
    /// the serving CLI (`BootSecuritySnapshot.servingRefusals`) and a
    /// release-signed worker (`WorkerServingGateTests`).
    @Test func startRefusalNamesEveryFactAndUnreadFails() throws {
        let good = ServingHardeningTests.good
        #expect(ProcessServingGate.startRefusal(inheritedExposingHandler: false, integrity: good) == nil)
        let unread = try #require(ProcessServingGate.startRefusal(inheritedExposingHandler: nil,
                                                                  integrity: ProcessIntegrity.Reading()))
        #expect(unread.hasPrefix("this process is unable to say which exception handlers it was started with; "))
        var traced = good
        traced.traced = true
        let refusal = try #require(ProcessServingGate.startRefusal(inheritedExposingHandler: true, integrity: traced))
        #expect(refusal.hasPrefix("this process is started with an exception handler"))
        #expect(refusal.hasSuffix("; " + ProcessIntegrity.Problem.traced.phrase))
        // The serving CLI's detail is the same sentence.
        let hardening = ServingHardening(ipcPolicy: 0x303, inheritedExposingHandler: true, integrity: traced)
        #expect(hardening.issues.map(\.detail) == [refusal])
    }
}

/// The enclave helper does not take the serving gate: every key it uses is a
/// fresh Secure Enclave key whose private half never leaves the Secure
/// Enclave, and it receives no prompt, answer or serving key. Should it ever
/// load a persistent key, this fails and the gate must be added there.
@Suite("Enclave helper keys")
struct EnclaveHelperKeysTests {
    @Test func theEnclaveHelperCreatesOnlyEphemeralKeys() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/darkbloom-enclave-cli/EnclaveCLI.swift"),
                                encoding: .utf8)
        #expect(source.contains("SecureEnclaveIdentity.createEphemeral()"))
        for persistent in ["PersistentEnclaveKey", "NodeKeyPair", "Keychain", "SecItem", "debugPersisted",
                           "debugLoadExisting", "AppAttest", "dataRepresentation"] {
            #expect(!source.contains(persistent), "\(persistent)")
        }
    }
}
