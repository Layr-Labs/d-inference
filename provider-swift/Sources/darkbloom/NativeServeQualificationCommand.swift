import Foundation
import ProviderCore

/// Hidden physical qualification mode. Deliberately bypasses Start, installed
/// authentication, APNs registration, launch agents, update and fan services.
enum NativeServeQualificationCommand {
    static let argument = "--native-serve-qualification-v1"

    static func runHosted(_ arguments: [String]) -> Never {
        guard arguments.count == 3,
              ProcessInfo.processInfo.environment[NativeServeQualification.environmentKey] == "1" else { exit(78) }
        let signals = ProviderSignalHandler { _ = await ProviderTermination.shared.request() }
        Task {
            do {
                try await NativeServeQualification.run(coordinatorURL: arguments[1], directory: arguments[2])
                withExtendedLifetime(signals) {}
                exit(0)
            } catch {
                // Errors can contain model/template data. Keep output fixed;
                // the coordinator's typed evidence diagnoses verification.
                FileHandle.standardError.write(Data("native serving qualification failed\n".utf8))
                exit(78)
            }
        }
        dispatchMain()
    }
}
