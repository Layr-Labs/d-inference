import DarkbloomProcessHardening
import ProviderAppAttest
import Testing
@testable import darkbloom

/// A process that could not remove the debugging handles it was started with
/// runs only the diagnostics that say so.
@Suite struct StartupHardeningGateTests {
    static let clean = ProcessStartupHardening.Outcome(
        inherited: .init(task: 0x2800, thread: 0), remaining: .init(task: 0, thread: 0), removalAccepted: true)
    static let handlerLeft = ProcessStartupHardening.Outcome(
        inherited: .init(task: 0x3FFE, thread: 0), remaining: .init(task: 0x400, thread: 0), removalAccepted: true)
    static let removalRefused = ProcessStartupHardening.Outcome(
        inherited: .init(task: 0x3FFE, thread: 0), remaining: .init(task: 0, thread: 0), removalAccepted: false)
    static let unreadable = ProcessStartupHardening.Outcome(
        inherited: nil, remaining: nil, removalAccepted: true)

    @Test func cleanProcessRunsEveryCommand() {
        for arguments in [["start", "--foreground"], ["start", "--local", "--here"], ["login"], ["models", "download"],
                          [AppAttestWorkerHost.argument], [NativeServeQualificationCommand.argument], ["cluster", "member-identity"], []] {
            #expect(StartupHardeningGate.admits(arguments, outcome: Self.clean), "\(arguments)")
        }
    }

    @Test(arguments: [handlerLeft, removalRefused, unreadable])
    func otherwiseOnlyDiagnosticsRun(outcome: ProcessStartupHardening.Outcome) {
        #expect(!outcome.isClean)
        for arguments in [["start", "--foreground"], ["start", "--local", "--here"], ["start"], ["serve"],
                          [AppAttestWorkerHost.argument], [NativeServeQualificationCommand.argument],
                          [AppAttestQualificationCommand.argument], ["--opencode"], ["cluster", "member-identity"],
                          ["login"], ["benchmark"], ["unknown-command"]] {
            #expect(!StartupHardeningGate.admits(arguments, outcome: outcome), "\(arguments)")
        }
        for arguments in [["doctor"], ["verify"], ["status"], ["logs"], ["--version"], ["--help"], ["help"], []] {
            #expect(StartupHardeningGate.admits(arguments, outcome: outcome), "\(arguments)")
        }
        #expect(StartupHardeningGate.refusal.contains("will not serve"))
        #expect(StartupHardeningGate.refusal.contains("doctor"))
    }

    /// Apple's platform restrictions: the enhanced policy at version 2 or
    /// later, not relaxed for a simulated, translated or opted-out task.
    @Test func platformRestrictionsNeedEnhancedVersionTwoUnrelaxed() {
        let restricted: [UInt32] = [0x0403, 0x0603, 0x0407, 0x0C03]
        let not: [UInt32?] = [nil, 0x0001, 0x0003, 0x0103, 0x0203, 0x0401, 0x0423, 0x0443, 0x0483]
        for policy in restricted {
            #expect(MachIPCPolicy.isPlatformRestricted(policy), "\(String(policy, radix: 16))")
        }
        for policy in not {
            #expect(!MachIPCPolicy.isPlatformRestricted(policy), "\(policy.map { String($0, radix: 16) } ?? "nil")")
        }
    }

    /// Doctor says whether the kernel applied platform restrictions, and never
    /// fails a clean process for lacking them (a local or test build).
    @Test func doctorReportsPlatformRestrictions() {
        let on = ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0), remaining: .init(task: 0, thread: 0), removalAccepted: true,
            ipcPolicy: 0x0403)
        #expect(StartupHardeningGate.doctorCheck(on).status == .pass)
        #expect(StartupHardeningGate.doctorCheck(on).detail.contains("platform restrictions on"))
        #expect(StartupHardeningGate.doctorCheck(Self.clean).status == .pass)
        #expect(StartupHardeningGate.doctorCheck(Self.clean).detail.contains("platform restrictions off"))
    }
}
