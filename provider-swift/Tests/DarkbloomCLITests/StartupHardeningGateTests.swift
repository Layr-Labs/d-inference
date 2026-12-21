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

    @Test func secretReadsRequireConfirmedStartupHardening() {
        #expect(StartupHardeningGate.allowsSecretReads(Self.clean))
        #expect(!StartupHardeningGate.allowsSecretReads(nil))
    }

    @Test func cleanProcessRunsEveryCommand() {
        for arguments in [["start", "--foreground"], ["start", "--local", "--here"], ["login"], ["models", "download"],
                          [AppAttestWorkerHost.argument], [NativeServeQualificationCommand.argument], ["cluster", "member-identity"], []] {
            #expect(StartupHardeningGate.admits(arguments, outcome: Self.clean, coreImageDiagnosticsOff: true),
                    "\(arguments)")
        }
    }

    @Test(arguments: [handlerLeft, removalRefused, unreadable])
    func otherwiseOnlyDiagnosticsRun(outcome: ProcessStartupHardening.Outcome) {
        #expect(!outcome.isClean)
        #expect(!StartupHardeningGate.allowsSecretReads(outcome))
        Self.expectOnlyDiagnostics(outcome: outcome, coreImageDiagnosticsOff: true)
        Self.expectOnlyDiagnostics(outcome: outcome, coreImageDiagnosticsOff: false)
        let refusal = StartupHardeningGate.refusal(outcome: outcome)
        #expect(refusal.contains("startup hardening could not be applied; this process will not serve"))
        #expect(refusal.contains("doctor"))
    }

    /// A clean process whose Core Image diagnostics could not be turned off
    /// runs only the diagnostics too, and says why.
    @Test func coreImageDiagnosticsLeftOnAdmitOnlyDiagnostics() {
        Self.expectOnlyDiagnostics(outcome: Self.clean, coreImageDiagnosticsOff: false)
        let refusal = StartupHardeningGate.refusal(outcome: Self.clean)
        #expect(refusal.contains("Core Image and ImageIO diagnostics could not be turned off; this process will not serve"))
        #expect(refusal.contains("doctor"))
    }

    /// So does one in which a Core Image or ImageIO setting that cannot be
    /// held off is stored as a preference; the refusal names it.
    @Test func aStoredCoreImageSettingAdmitsOnlyDiagnostics() {
        Self.expectOnlyDiagnostics(outcome: Self.clean, coreImageDiagnosticsOff: true,
                                   storedCoreImageSettings: ["CI_FILTERS_DIR"])
        let refusal = StartupHardeningGate.refusal(outcome: Self.clean, coreImageDiagnosticsOff: true,
                                                   storedCoreImageSettings: ["CI_FILTERS_DIR", "CI_LOG_FILE"])
        #expect(refusal.contains("(CI_FILTERS_DIR, CI_LOG_FILE)"))
        #expect(refusal.contains("will not serve"))
        #expect(StartupHardeningGate.refusal(outcome: Self.handlerLeft, coreImageDiagnosticsOff: true,
                                             storedCoreImageSettings: ["CI_LOG_FILE"])
            .contains("startup hardening could not be applied"), "what failed first")
    }

    /// The commands whose process serves have their environment scrubbed at
    /// launch, before MLX reads it; no other command's is.
    @Test func servingCommandsScrubTheirEnvironmentAtLaunch() {
        for arguments in [["start"], ["start", "--foreground"], ["start", "--local", "--here"],
                          [NativeServeQualificationCommand.argument], Darkbloom.expandingToolShortcuts(["--opencode"])] {
            #expect(StartupHardeningGate.scrubsServingEnvironment(arguments), "\(arguments)")
        }
        for arguments in [["doctor"], ["benchmark"], ["cluster", "worker-owner"], ["models", "download"],
                          [AppAttestWorkerHost.argument], []] {
            #expect(!StartupHardeningGate.scrubsServingEnvironment(arguments), "\(arguments)")
        }
    }

    private static func expectOnlyDiagnostics(outcome: ProcessStartupHardening.Outcome, coreImageDiagnosticsOff: Bool,
                                              storedCoreImageSettings: [String] = []) {
        func admits(_ arguments: [String]) -> Bool {
            StartupHardeningGate.admits(arguments, outcome: outcome, coreImageDiagnosticsOff: coreImageDiagnosticsOff,
                                        storedCoreImageSettings: storedCoreImageSettings)
        }
        for arguments in [["start", "--foreground"], ["start", "--local", "--here"], ["start"], ["serve"],
                          [AppAttestWorkerHost.argument], [NativeServeQualificationCommand.argument],
                          [AppAttestQualificationCommand.argument], ["--opencode"], ["cluster", "member-identity"],
                          ["login"], ["benchmark"], ["unknown-command"]] {
            #expect(!admits(arguments), "\(arguments)")
        }
        for arguments in [["doctor"], ["verify"], ["status"], ["logs"], ["--version"], ["--help"], ["help"], []] {
            #expect(admits(arguments), "\(arguments)")
        }
    }

    /// Apple's platform restrictions: the enhanced policy at V1 or later, not
    /// relaxed for a simulated, translated or opted-out task. The level is an
    /// enumerated field (V0 0x100, V1 0x200, V2 0x300, V3 0x400, mask 0x700,
    /// `osfmk/ipc/ipc_types.h`): macOS 27 reported 0x103 for the hardened
    /// runtime alone, 0x303 for the shipped entitlements and 0x403 for level
    /// "3". V0 has no task-port rule.
    @Test func platformRestrictionsNeedEnhancedVersionOneUnrelaxed() {
        let restricted: [UInt32] = [0x0203, 0x0303, 0x0403, 0x0703, 0x0407]
        let not: [UInt32?] = [nil, 0x0001, 0x0003, 0x0103, 0x0102, 0x0201, 0x0401, 0x0323, 0x0343, 0x0383, 0x0423]
        #expect(MachIPCPolicy.enhancedVersion(0x0103) == 0)
        #expect(MachIPCPolicy.enhancedVersion(0x0203) == 1)
        #expect(MachIPCPolicy.enhancedVersion(0x0303) == 2)
        #expect(MachIPCPolicy.enhancedVersion(0x0403) == 3)
        #expect(MachIPCPolicy.enhancedVersion(0x0003) == nil)
        #expect(MachIPCPolicy.enhancedVersion(0x0001) == nil)
        #expect(MachIPCPolicy.enhancedVersion(nil) == nil)
        // Relaxed keeps its level, and says so separately.
        #expect(MachIPCPolicy.enhancedVersion(0x0343) == 2)
        #expect(MachIPCPolicy.isRelaxed(0x0343))
        #expect(!MachIPCPolicy.isRelaxed(0x0303))
        for policy in restricted {
            #expect(MachIPCPolicy.isPlatformRestricted(policy), "\(String(policy, radix: 16))")
        }
        for policy in not {
            #expect(!MachIPCPolicy.isPlatformRestricted(policy), "\(policy.map { String($0, radix: 16) } ?? "nil")")
        }
    }

    /// Doctor says what the kernel applied, never attributes a missing policy to
    /// the build alone, and never fails a clean process for lacking it (a local
    /// or test build).
    @Test func doctorReportsPlatformRestrictions() {
        func outcome(_ policy: UInt32?) -> ProcessStartupHardening.Outcome {
            .init(inherited: .init(task: 0, thread: 0), remaining: .init(task: 0, thread: 0), removalAccepted: true,
                  ipcPolicy: policy)
        }
        let on = StartupHardeningGate.doctorCheck(outcome(0x0303))
        #expect(on.status == .pass)
        #expect(on.detail.contains("platform restrictions on (kernel level V2,"))
        #expect(on.detail.contains("SIP"))
        let off = StartupHardeningGate.doctorCheck(outcome(0x0103))
        #expect(off.status == .pass)
        #expect(off.detail.contains("platform restrictions off (kernel level V0"))
        let relaxed = StartupHardeningGate.doctorCheck(outcome(0x0343))
        #expect(relaxed.detail.contains("platform restrictions relaxed"))
        let unreported = StartupHardeningGate.doctorCheck(Self.clean)
        #expect(unreported.status == .pass)
        #expect(unreported.detail.contains("platform restrictions not reported by this macOS"))
        for check in [on, off, relaxed, unreported] {
            #expect(!check.detail.contains("not a signed release build"), "\(check.detail)")
        }
    }
}
