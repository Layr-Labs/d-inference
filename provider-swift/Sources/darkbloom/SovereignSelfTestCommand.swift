import ArgumentParser
import DarkbloomProcessHardening
import Darwin
import Foundation
import ProviderCore

/// Runs the real ZTEP v0 Sovereign Serving Mode activation path
/// (`SovereignActivation.activateForServing`) in the live `darkbloom` binary
/// and prints a machine-readable JSON report of the activation decision,
/// posture vector, and remediation lines.
///
/// Used by `scripts/verify-sovereign-mode-m5.sh` (T1, T2) to verify the real
/// `darkbloom` binary end-to-end rather than standalone helper scripts.
struct SovereignSelfTest: AsyncParsableCommand {
    static let argument = "--sovereign-selftest"

    static let configuration = CommandConfiguration(
        commandName: "sovereign-selftest",
        abstract: "Evaluate ZTEP v0 Sovereign Serving Mode posture and print JSON.",
        shouldDisplay: false
    )

    @Flag(help: "Arm sovereign crash suppression (skipping PanicHook), print READY <pid>, and pause for SIGABRT verification.")
    var holdForAbort = false

    @Flag(help: "Force sovereign crash suppression even if non-signal preflight checks (such as unsigned debug builds) fail.")
    var forceArmSignalsForTest = false

    mutating func run() async throws {
        Self.execute(holdForAbort: holdForAbort, forceArmSignalsForTest: forceArmSignalsForTest)
    }

    static func runIfRequested(_ rawArgs: [String]) {
        guard rawArgs.first == argument else { return }
        let rest = Set(rawArgs.dropFirst())
        execute(
            holdForAbort: rest.contains("--hold-for-abort"),
            forceArmSignalsForTest: rest.contains("--force-arm-signals-for-test")
        )
        Darwin.exit(0)
    }

    private struct Report: Encodable {
        let active: Bool
        let tier: String
        let disabledByOperator: Bool
        let violations: [String]
        let remediationLines: [String]
        let scrubbedEnvironmentKeys: [String]
        let posture: SovereignPostureVector

        enum CodingKeys: String, CodingKey {
            case active, tier, violations, posture
            case disabledByOperator = "disabled_by_operator"
            case remediationLines = "remediation_lines"
            case scrubbedEnvironmentKeys = "scrubbed_environment_keys"
        }
    }

    private static func execute(holdForAbort: Bool, forceArmSignalsForTest: Bool) {
        let bootSecurity = BootSecuritySnapshot.live()
        let result = SovereignActivation.activateForServing(bootSecurity: bootSecurity)

        if result.active {
            // Mirror StartCommand+Modes: skip PanicHook and re-assert SA_ONSTACK _exit handlers.
            _ = ProcessStartupHardening.reassertCrashSignalSuppression()
        } else if holdForAbort && forceArmSignalsForTest {
            _ = ProcessStartupHardening.applySovereign()
            _ = ProcessStartupHardening.reassertCrashSignalSuppression()
        }

        let report = Report(
            active: result.active,
            tier: result.tier,
            disabledByOperator: result.disabledByOperator,
            violations: result.violations.map(\.rawValue),
            remediationLines: result.remediationLines,
            scrubbedEnvironmentKeys: ProcessStartupHardening.outcome?.scrubbedEnvironmentKeys ?? [],
            posture: result.postureVector
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(report) {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }

        if holdForAbort {
            let line = "READY \(getpid())\n"
            FileHandle.standardOutput.write(Data(line.utf8))
            fflush(stdout)
            while true { pause() }
        }
    }
}
