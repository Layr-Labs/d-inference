import DarkbloomProcessHardening
import Darwin
import Foundation
import XCTest

final class HardeningTests: XCTestCase {
    func testForbiddenNamesAndPrefixesAreCaseSensitive() {
        let forbidden = [
            "METAL_CAPTURE_ENABLED", "MTL_DEBUG_LAYER", "DYLD_LIBRARY_PATH", "MallocStackLogging", "MALLOC_DEBUG",
            "CFNETWORK_DIAGNOSTICS", "SSLKEYLOGFILE", "XBS_IS_CHROOTED", "LD_PRELOAD", "NSZombieEnabled",
            "OBJC_DEBUG_POOL_ALLOCATION", "GT_HOST_URL_MTL", "GPUTOOLS_CAPTURE_ENABLED", "MLX_METAL_DEBUG",
            "Malloc\u{301}",
        ]
        let allowed = ["PATH", "XPC_SERVICE_NAME", "metal_capture", "SSLKEYLOGFILE_BACKUP", "MLX_METAL", "mallocless"]
        XCTAssertFalse(PreDyldTrampoline.isForbiddenEnvironmentVariable("SSL\u{212A}EYLOGFILE"))
        let environment = Dictionary(uniqueKeysWithValues: (forbidden + allowed).map { ($0, "value") })
        XCTAssertEqual(PreDyldTrampoline.forbiddenEnvironmentVariables(in: environment), forbidden.sorted())
        let sanitized = PreDyldTrampoline.sanitizedEnvironment(environment, sentinelKey: "probe", sentinelValue: "set")
        XCTAssertEqual(sanitized, Dictionary(uniqueKeysWithValues: allowed.map { ($0, "value") } + [("probe", "set")]))
    }

    func testSanitizationKeepsExposureTaint() {
        let key = PreDyldTrampoline.exposingHandlerKey
        XCTAssertNil(PreDyldTrampoline.sanitizedEnvironment([:])[key])
        XCTAssertEqual(PreDyldTrampoline.sanitizedEnvironment([:], taintExposingHandler: true)[key], "1")
        XCTAssertEqual(PreDyldTrampoline.sanitizedEnvironment([key: "1"], taintExposingHandler: false)[key], "1")
        let distinctName = "DAR\u{212A}BLOOM_PRE_DYLD_EXPOSING_HANDLER"
        XCTAssertEqual(PreDyldTrampoline.sanitizedEnvironment([distinctName: "allowed"])[distinctName], "allowed")
    }

    func testRealReexecClearsEnvironmentCoreLimitsAndMachPorts() throws {
        let result = try probe(["reexec"])
        XCTAssertEqual(result.reason, .exit)
        XCTAssertEqual(result.status, 0, result.stderr)
    }

    func testLoopGuardRefusesASecondExec() throws {
        let result = try probe(["loop-guard"])
        XCTAssertEqual(result.reason, .exit)
        XCTAssertEqual(result.status, EXIT_FAILURE)
        XCTAssertEqual(result.stderr, "darkbloom: forbidden environment remains after startup re-exec\n")
    }

    func testPOSIXScrubReturnsOnlySortedNames() throws {
        let result = try probe(["scrub"])
        XCTAssertEqual(result.reason, .exit)
        XCTAssertEqual(result.status, 0, result.stderr)
    }

    func testEachFatalSignalExitsWithoutReraising() throws {
        let signals: [(Int32, String)] = [
            (SIGABRT, "SIGABRT"), (SIGILL, "SIGILL"), (SIGQUIT, "SIGQUIT"), (SIGSYS, "SIGSYS"), (SIGTRAP, "SIGTRAP"),
            (SIGSEGV, "SIGSEGV"), (SIGBUS, "SIGBUS"), (SIGFPE, "SIGFPE"), (SIGXCPU, "SIGXCPU"), (SIGXFSZ, "SIGXFSZ"),
        ]
        XCTAssertEqual(CrashSignalSuppression.fatalCrashSignals, signals.map(\.0))
        for (signal, name) in signals {
            let result = try probe(["signal", String(signal)])
            XCTAssertEqual(result.reason, .exit, name)
            XCTAssertEqual(result.status, 128 + signal, result.stderr)
            XCTAssertEqual(result.stderr, "darkbloom: fatal \(name)\n")
        }
    }

    private func probe(_ arguments: [String]) throws -> (reason: Process.TerminationReason, status: Int32, stderr: String) {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("HardeningProbe")
        process.arguments = arguments
        process.environment = [:]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        return (process.terminationReason, process.terminationStatus,
                String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}
