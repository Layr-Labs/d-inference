import Foundation
import ProviderCore
import ProviderCoreFoundation

extension Start {
    /// The read for the registration, left to the service (`RegistrationRead`);
    /// nil without the switch, and under Autopilot consent, whose inventory
    /// needs its numbers when the service is made.
    static func registrationRead(
        of models: [ModelInfo], autopilot: ModelAutopilotSettings,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        verifiedWeightHashesFile: URL? = VerifiedWeightHashStore.path(),
        resolveLocalPath: @escaping @Sendable (String) -> URL? = { ModelScanner.resolveLocalPath(modelID: $0) }
    ) -> RegistrationRead? {
        guard RegistrationRead.isOn(environment: environment), !autopilot.hasConsent else { return nil }
        return RegistrationRead(
            loadsModelByModel: StartupModelReads.isOn(environment: environment),
            makeReadOnce: { readOnce(for: models, environment: environment, resolveLocalPath: resolveLocalPath) },
            read: { model, readOnce in
                let (_, hashes, fingerprints) = attachWeightHashes(
                    to: [model], verifiedWeightHashesFile: verifiedWeightHashesFile, readOnce: readOnce,
                    chosen: [model.id], resolveLocalPath: resolveLocalPath)
                return RegistrationRead.Numbers(hashes: hashes, fingerprints: fingerprints)
            })
    }

    static func readOnce(
        for models: [ModelInfo], environment: [String: String] = ProcessInfo.processInfo.environment,
        resolveLocalPath: (String) -> URL? = { ModelScanner.resolveLocalPath(modelID: $0) }
    ) -> StartupReadOnce? {
        StartupReadOnce.forStart(
            directories: models.filter(\.mayTakeRegistrationRead).compactMap { resolveLocalPath($0.id) },
            environment: environment)
    }
}
