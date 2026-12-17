import Darwin
import DarkbloomProcessHardening
import XCTest
@testable import DarkbloomClusterWorker

/// The rank's release serving gate from fixed readings: a release-signed
/// worker refuses before any key or request reaches it, and stops before a
/// request or batch once another process has modified it; a local build
/// reports only.
final class WorkerServingGateTests: XCTestCase {
    /// As a launchd-started Developer ID release reads: hardened runtime,
    /// slid, never touched by another process.
    private let good = ProcessIntegrity.Reading(developerMode: false, traced: false, translated: false,
                                                codeSigningStatus: 0x2201_1311, slide: 0x40_0000,
                                                externalModifications: 0)

    func testReleaseBuildEnforcesWithoutATeamIdentifier() {
        XCTAssertTrue(ProcessServingGate.enforced(teamIdentifier: "SLDQ2GJ6TL"))
        for team in [nil, "", "ABCDE12345", "sldq2gj6tl"] as [String?] {
            XCTAssertFalse(ProcessServingGate.enforced(teamIdentifier: team, releaseBuild: false))
            XCTAssertTrue(ProcessServingGate.enforced(teamIdentifier: team, releaseBuild: true))
            XCTAssertFalse(WorkerServingGate.live(teamIdentifier: { team }, releaseBuild: false).enforced)
            XCTAssertTrue(WorkerServingGate.live(teamIdentifier: { team }, releaseBuild: true).enforced)
        }
    }

    func testScrubsLoaderAndDiagnosticSettingsWithoutRemovingRuntimeSettings() {
        let removed = ["DYLD_PRINT_LIBRARIES", "METAL_DEBUG_ERROR_MODE", "MTL_CAPTURE_ENABLED",
                       "MallocStackLogging", "LD_PRELOAD", "NSZombieEnabled", "OBJC_DEBUG_POOL_ALLOCATION",
                       "CFNETWORK_DIAGNOSTICS", "SSLKEYLOGFILE", "XBS_IS_CHROOTED"]
        let retained = ["MLX_METAL_FAST_SYNCH", "JACCL_DEBUG", "PATH"]
        let environment = Dictionary(uniqueKeysWithValues: (removed + retained).map { ($0, "fixture") })
        var scrubbed = environment
        WorkerProcessHardening.scrubEnvironment(environment: environment) { scrubbed.removeValue(forKey: $0) }
        XCTAssertEqual(Set(scrubbed.keys), Set(retained))
    }

    func testCoreDumpLimitsMustBeSetAndReadBackAsZero() {
        XCTAssertThrowsError(try WorkerProcessHardening.disableCoreDumps(setLimit: { _ in -1 }, getLimit: { _ in
            XCTFail("should fail before reading back a failed write")
            return 0
        }))
        XCTAssertThrowsError(try WorkerProcessHardening.disableCoreDumps(setLimit: { _ in 0 }, getLimit: { _ in -1 }))
        for (soft, hard): (rlim_t, rlim_t) in [(1, 0), (0, 1)] {
            XCTAssertThrowsError(try WorkerProcessHardening.disableCoreDumps(setLimit: { _ in 0 }, getLimit: {
                $0 = rlimit(rlim_cur: soft, rlim_max: hard)
                return 0
            }))
        }
        XCTAssertNoThrow(try WorkerProcessHardening.disableCoreDumps(setLimit: {
            XCTAssertEqual($0.rlim_cur, 0)
            XCTAssertEqual($0.rlim_max, 0)
            return 0
        }, getLimit: { _ in 0 }))
    }

    func testDebuggerDenialFailsClosed() {
        XCTAssertThrowsError(try WorkerProcessHardening.denyDebuggerAttachment(denyAttach: { -1 }))
        XCTAssertNoThrow(try WorkerProcessHardening.denyDebuggerAttachment(denyAttach: { 0 }))
    }

    func testCrashHandlerOnlyTakesFatalCrashSignals() {
        XCTAssertEqual(Set(WorkerProcessHardening.fatalCrashSignals),
                       [SIGABRT, SIGILL, SIGQUIT, SIGSYS, SIGTRAP, SIGSEGV, SIGBUS, SIGFPE, SIGXCPU, SIGXFSZ])
    }

    func testAReleaseWorkerRefusesAtStartAndUnreadFails() {
        let gate = WorkerServingGate(enforced: true)
        XCTAssertNoThrow(try gate.requireAtStart(inheritedExposingHandler: false, integrity: good))
        for exposing in [true, nil] as [Bool?] {
            XCTAssertThrowsError(try gate.requireAtStart(inheritedExposingHandler: exposing, integrity: good)) {
                XCTAssertTrue("\($0)".contains("will not serve: this process is"), "\($0)")
                XCTAssertTrue("\($0)".contains("exception handler"), "\($0)")
            }
        }
        var debuggable = good
        debuggable.codeSigningStatus = 0x2201_1315 // CS_GET_TASK_ALLOW
        XCTAssertThrowsError(try gate.requireAtStart(inheritedExposingHandler: false, integrity: debuggable)) {
            XCTAssertTrue("\($0)".contains(ProcessIntegrity.Problem.debuggable.phrase), "\($0)")
        }
        XCTAssertThrowsError(try gate.requireAtStart(inheritedExposingHandler: false, integrity: ProcessIntegrity.Reading()))
    }

    func testALocalWorkerOnlyReports() {
        let gate = WorkerServingGate(enforced: false)
        XCTAssertNoThrow(try gate.requireAtStart(inheritedExposingHandler: nil, integrity: ProcessIntegrity.Reading()))
        XCTAssertNoThrow(try gate.requireBeforeBatch(externalModifications: { nil }, traced: { nil }))
    }

    func testTheTripwireStopsAReleaseWorkerAndFailsClosed() {
        let gate = WorkerServingGate(enforced: true)
        XCTAssertNoThrow(try gate.requireBeforeBatch(externalModifications: { 0 }, traced: { false }))
        for (modifications, traced) in [(Int64(1), false), (nil, false), (0, true), (0, nil)] as [(Int64?, Bool?)] {
            XCTAssertThrowsError(try gate.requireBeforeBatch(externalModifications: { modifications }, traced: { traced })) {
                XCTAssertTrue("\($0)".contains("stopped serving: this process is"), "\($0)")
            }
        }
    }
}
