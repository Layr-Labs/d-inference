import ArgumentParser
import ProviderCore
import Testing
@testable import darkbloom

@Suite("Installed worker-owner CLI")
struct ClusterWorkerOwnerCommandTests {
    @Test("fixed stdio command parses without IO")
    func fixedCommand() throws {
        let command = try Cluster.WorkerOwner.parse(["--stdio"])
        #expect(command.stdio)
        #expect(try Darkbloom.parseAsRoot(["cluster", "worker-owner", "--stdio"]) is Cluster.WorkerOwner)
    }

    @Test func refusesBeforeHardeningIfLaunchChecksFail() {
        let verdicts: [(ServiceLaunchCheck.Verdict, BootstrapLookupCheck.Verdict, ServingVolumeCheck.Verdict)] = [
            (.refuse(.startedByAnotherProgram), .serve, .serve),
            (.serve, .refuseUncheckedLookups, .serve),
            (.serve, .serve, .refuse(path: "/Volumes/External/darkbloom", mountPoint: "/Volumes/External", .externalDisk)),
        ]
        for (launch, lookup, volume) in verdicts {
            let checks = Start.ServiceLaunchTesting(verdict: launch, startService: { _ in
                Issue.record("A service part must never ask launchd to start it")
                return false
            }, lookupVerdict: lookup, volumeVerdict: volume)
            Start.$serviceLaunchForTesting.withValue(checks) {
                #expect(throws: ExitCode.failure) {
                    try Cluster.WorkerOwner.applyServingHardening(scrubEnvironment: { Issue.record("Launch check must run first") })
                }
            }
        }
    }

    @Test(arguments: ["core dumps", "debugger", "serving posture"])
    func refusesIfAnyServingProtectionFails(failure: String) {
        enum Refusal: Error { case coreDumps, debugger }
        let checks = Start.ServiceLaunchTesting(verdict: .serve, startService: { _ in false })
        var calls: [String] = []
        func apply() throws {
            try Start.$serviceLaunchForTesting.withValue(checks) {
                try Cluster.WorkerOwner.applyServingHardening(
                    scrubEnvironment: { calls.append("scrub") },
                    disableDumps: {
                        calls.append("core dumps")
                        if failure == "core dumps" { throw Refusal.coreDumps }
                    },
                    denyDebugger: {
                        calls.append("debugger")
                        if failure == "debugger" { throw Refusal.debugger }
                    },
                    hardening: {
                        calls.append("serving posture")
                        return ServingHardening(ipcPolicy: nil, inheritedExposingHandler: nil, integrity: .init())
                    })
            }
        }
        #expect(throws: (any Error).self) { try apply() }
        let order = ["scrub", "core dumps", "debugger", "serving posture"]
        #expect(calls == Array(order.prefix(through: order.firstIndex(of: failure)!)))
    }

    @Test("worker-owner does not accept runtime settings or an alternate config path")
    func refusedOverrides() {
        for arguments in [[], ["--stdio", "--config", "/tmp/other"], ["--stdio", "--model-dir", "/model"],
            ["--stdio", "--environment", "KEY=VALUE"], ["--stdio", "--capacity", "1"],
            ["--stdio", "--ready-template", "fixture"], ["--stdio", "--lease-directory", "/tmp/other"]] {
            #expect(throws: (any Error).self) { _ = try Cluster.WorkerOwner.parse(arguments) }
        }
    }
}
