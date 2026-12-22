import Foundation
import Testing
@testable import ProviderCore

@Suite("Security command execution")
struct SecurityCommandRunnerTests {
    @Test("Both output streams are drained beyond pipe capacity")
    func capturesVerboseChild() throws {
        let result = try SecurityCommandRunner.live.run("/bin/sh", ["-c", """
            /usr/bin/head -c 131072 /dev/zero
            /usr/bin/head -c 131072 /dev/zero >&2
            exit 7
            """])
        #expect(result.terminationStatus == 7)
        #expect(result.stdout == String(repeating: "\0", count: 131072))
        #expect(result.stderr == String(repeating: "\0", count: 131072))
    }

    @Test("Output is drained while every cooperative thread waits on a command")
    func drainsWhileCooperativePoolIsBlocked() async throws {
        // The cooperative pool has one thread per active processor. Each task
        // holds its thread first, so all of them wait in `run` at the same time.
        let width = ProcessInfo.processInfo.activeProcessorCount
        let runner = SecurityCommandRunner.bounded(timeout: 10)
        let outputs = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<width {
                group.addTask {
                    usleep(200_000)
                    return try runner.run("/bin/echo", ["drained"]).stdout
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(outputs == Array(repeating: "drained\n", count: width))
    }

    @Test("Launch errors remain errors")
    func launchFailure() {
        #expect(throws: (any Error).self) {
            try SecurityCommandRunner.live.run("/nonexistent/darkbloom-test-command", [])
        }
    }

    @Test("MDM keeps its nonzero-with-output policy and trusts no configured host")
    func enrollmentStatus() {
        let output = "MDM enrollment: Yes\nMDM server: https://coordinator.example/mdm/connect\n"
        let runner = SecurityCommandRunner { path, arguments in
            #expect(path == "/usr/bin/profiles")
            #expect(arguments == ["status", "-type", "enrollment"])
            return SecurityCommandResult(terminationStatus: 1, stdout: output)
        }
        // A coordinator host outside the fixed Darkbloom hosts is never ours,
        // whatever a config names: it could be an employer's MDM.
        #expect(checkMDMEnrollment(runner: runner)
            == .enrolledOtherMDM(serverURL: "https://coordinator.example/mdm/connect"))
        #expect(checkMDMEnrollment(runner: result(status: 1)) == .checkFailed)
        #expect(checkMDMEnrollment(runner: result(status: 0)) == .notEnrolled)
    }

    @Test("Security probes retain their existing output and launch-failure policies")
    func probePolicies() {
        #expect(checkRDMADisabled(runner: result(status: 0, stdout: "disabled\n")))
        #expect(!checkRDMADisabled(runner: result(status: 1, stdout: "disabled\n")))
        #expect(!checkRDMADisabled(runner: result(status: 0, stdout: "enabled")))
        #expect(checkHardenedRuntimeEnabled(runner: result(status: 1, stderr: """
            CodeDirectory v=20400 size=270 flags=0x10000(runtime) hashes=2+3 location=embedded
            """)))
        #expect(!checkHardenedRuntimeEnabled(runner: result(status: 0, stdout: "runtime")))
        #expect(systemVolumeHash(runner: result(status: 1,
            stdout: "APFS Snapshot Name: com.apple.os.update-ABC123\n")) == "ABC123")
        let unavailable = SecurityCommandRunner { _, _ in throw CocoaError(.fileNoSuchFile) }
        #expect(!checkRDMADisabled(runner: unavailable))
        #expect(!checkHardenedRuntimeEnabled(runner: unavailable))
        #expect(systemVolumeHash(runner: unavailable) == nil)
        #expect(checkMDMEnrollment(runner: unavailable) == .checkFailed)
    }

    @Test("Hardened runtime reads the flags field, not the executable path")
    func hardenedRuntimeFlagsField() {
        let runner = SecurityCommandRunner { path, arguments in
            #expect(path == "/usr/bin/codesign")
            #expect(Array(arguments.prefix(2)) == ["--display", "--verbose"])
            #expect(arguments.count == 3)
            return SecurityCommandResult(terminationStatus: 0, stderr: """
                Executable=/Users/someone/runtime/flags=0x10000(runtime)/Fake.app/Contents/MacOS/fake
                CodeDirectory v=20400 size=270 flags=0x2(adhoc) hashes=2+3 location=embedded
                """)
        }
        #expect(!checkHardenedRuntimeEnabled(runner: runner))
        let hardened = SecurityCommandRunner { _, _ in
            SecurityCommandResult(terminationStatus: 0, stderr: """
                Executable=/Users/someone/Fake.app/Contents/MacOS/fake
                CodeDirectory v=20400 size=270 flags=0x10002(adhoc,runtime) hashes=2+3 location=embedded
                """)
        }
        #expect(checkHardenedRuntimeEnabled(runner: hardened))
    }

    @Test("The challenge reply's reads give up on a child that never exits and report not confirmed")
    func neverExitingChild() {
        // Every command becomes a real child that never exits, under a 1 s bound.
        let hung = SecurityCommandRunner { _, _ in
            try SecurityCommandRunner.bounded(timeout: 1).run("/bin/sleep", ["600"])
        }
        let started = Date()
        #expect(!checkRDMADisabled(runner: hung))
        #expect(authenticatedRootStatus(runner: hung) == nil)
        #expect(!checkSecureBootEnabled(runner: hung))
        #expect(SIPStatusChecker(runner: hung).status() == .unavailable(reason: "`csrutil status` did not answer in time"))
        #expect(!checkSIPEnabled(runner: hung, configuration: nil))
        #expect(Date().timeIntervalSince(started) < 30)
        for error in [SecurityCommandRunner.CommandError.timedOut, .outputTooLarge, .outputUnreadable, .exitUnobserved] {
            #expect(!checkRDMADisabled(runner: SecurityCommandRunner { _, _ in throw error }), "\(error)")
        }
        // One reply's four bounded reads stay well under the coordinator's 30 s.
        #expect(BootSecuritySnapshot.commandTimeout * 4 <= 20)
    }

    @Test("GPU discovery keeps exit-status, fallback and first-named-display policies")
    func gpuDiscoveryPolicies() throws {
        let output = #"{"SPDisplaysDataType":[{"sppci_model":""},{"sppci_model":"Apple M5 Max","sppci_cores":"40","sppci_gpu_core_count":"32"},{"sppci_model":"External GPU","sppci_cores":"99"}]}"#
        let runner = SecurityCommandRunner { path, arguments in
            #expect(path == "/usr/sbin/system_profiler")
            #expect(arguments == ["SPDisplaysDataType", "-json"])
            return SecurityCommandResult(terminationStatus: 0, stdout: output)
        }
        let gpu = try detectGPUInfo(runner: runner, fallback: { "fallback" })
        #expect(gpu.chipName == "Apple M5 Max")
        #expect(gpu.gpuCores == 40)
        for runner in [result(status: 1, stdout: output), result(status: 0, stdout: "invalid"),
                       result(status: 0, stdout: #"{"SPDisplaysDataType":[]}"#)] {
            let gpu = try detectGPUInfo(runner: runner, fallback: { "fallback" })
            #expect(gpu.chipName == "fallback")
            #expect(gpu.gpuCores == 0)
        }
        let legacy = try detectGPUInfo(runner: result(status: 0,
            stdout: #"{"SPDisplaysDataType":[{"sppci_model":"Apple M1","sppci_cores":"invalid","sppci_gpu_core_count":"8"}]}"#),
            fallback: { "fallback" })
        #expect(legacy.gpuCores == 8)
        let unavailable = SecurityCommandRunner { _, _ in throw CocoaError(.fileNoSuchFile) }
        #expect(throws: (any Error).self) {
            try detectGPUInfo(runner: unavailable, fallback: { "fallback" })
        }
    }

    private func result(status: Int32, stdout: String = "", stderr: String = "") -> SecurityCommandRunner {
        SecurityCommandRunner { _, _ in
            SecurityCommandResult(terminationStatus: status, stdout: stdout, stderr: stderr)
        }
    }
}
