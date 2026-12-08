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

    func testEnforcedOnlyForTheReleaseTeamSignature() {
        XCTAssertTrue(ProcessServingGate.enforced(teamIdentifier: "SLDQ2GJ6TL"))
        for team in [nil, "", "ABCDE12345", "sldq2gj6tl"] as [String?] {
            XCTAssertFalse(ProcessServingGate.enforced(teamIdentifier: team), "\(String(describing: team))")
        }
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
