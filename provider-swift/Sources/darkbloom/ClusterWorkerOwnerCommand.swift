import Foundation
import ArgumentParser
import ProviderCore

extension Cluster {
    struct WorkerOwner: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "worker-owner",
            abstract: "Serve one configured authenticated worker-owner connection.", shouldDisplay: false)
        @Flag(help: "Use the authenticated supervisor's standard input and output.")
        var stdio = false

        func validate() throws {
            guard stdio else { throw ValidationError("Expected cluster worker-owner --stdio.") }
        }

        static func applyServingHardening(
            scrubEnvironment: () -> Void = scrubDangerousEnvironment,
            disableDumps: () throws -> Void = disableCoreDumps,
            denyDebugger: () throws -> Void = denyDebuggerAttachment,
            hardening: () -> ServingHardening = { .live() }
        ) throws {
            guard ServiceLaunchCheck.enforcedInThisBuild || Start.serviceLaunchForTesting != nil else { return }
            try Start.requireServiceLaunch(.part)
            scrubEnvironment()
            try disableDumps()
            try denyDebugger()
            let issues = hardening().issues
            guard issues.isEmpty else {
                for issue in issues { printError("Worker owner will not serve: \(issue.detail)") }
                throw ExitCode.failure
            }
        }

        mutating func run() throws {
            try Self.applyServingHardening()
            // The fixed installed command takes no model, environment, ready
            // template, lease path, config override or capacity from its caller.
            let reference = try ClusterConfigurationStore.installedReference(
                providerConfiguration: ConfigManager.defaultConfigPath())
            DistributedInstalledOwner.installWorkerDiagnosticsLog()
            // The product's cache settings (the same saved settings and
            // switches the single-Mac tier reads) for the rank's root and
            // budgets. The rank's prefix-cache SSD key is this owner process's
            // own, held only in memory (`DistributedInstalledPrefixSSD`).
            ClusterPrefixCacheSettings.installProduct(
                providerConfiguration: try ConfigManager.defaultConfigPath())
            // The pair's live KV precision, resolved from the same saved
            // settings and switch the single-Mac engine reads.
            DistributedInstalledKVQuantization.installProduct(
                providerConfiguration: try ConfigManager.defaultConfigPath())
            try DistributedInstalledOwner.serve(reference: reference)
        }
    }
}
