// Copyright © 2026 Eigen Labs.

import Foundation

/// The full read for the registration, made by the service behind its
/// boot-security decision instead of by the start command before it
/// (`DARKBLOOM_START_LIST_WITH_READ`).
///
/// Only then is it certain that this process loads, so the kernel list of the
/// model it loads first can compile beside that read instead of behind it. The
/// numbers are the same, taken by the same function. Until they are there the
/// service loads nothing, opens no local API and doesn't connect
/// (`ProviderLoop.requireRegistrationNumbers`).
///
/// Not under Autopilot consent, whose inventory needs its numbers when the
/// service is made.
public struct RegistrationRead: Sendable {
    /// Off unless exactly `1`, the default on an M5 Ultra
    /// (`SDKFeatureDefaults.startupReadsOnce`); acts only
    /// together with `StartupReadOnce`.
    public static let environmentKey = "DARKBLOOM_START_LIST_WITH_READ"

    public static func isOn(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[environmentKey] == "1" && StartupReadOnce.isOn(environment: environment)
    }

    /// What the start command would have handed to the service: each model's
    /// digest, and its files' fingerprint taken before they were read. A model
    /// that can't be read has neither or only the fingerprint, as before.
    public struct Numbers: Sendable, Equatable {
        public var hashes: [String: String]
        public var fingerprints: [String: String]

        public init(hashes: [String: String] = [:], fingerprints: [String: String] = [:]) {
            self.hashes = hashes
            self.fingerprints = fingerprints
        }
    }

    /// Whether the first model loads while the others are read (`StartupModelReads`).
    let loadsModelByModel: Bool
    let makeReadOnce: @Sendable () -> StartupReadOnce?
    let read: @Sendable (_ model: ModelInfo, _ readOnce: StartupReadOnce?) -> Numbers

    /// `makeReadOnce`: a fresh one for each service that reads. `read`: the
    /// numbers of one model.
    public init(
        loadsModelByModel: Bool = false,
        makeReadOnce: @escaping @Sendable () -> StartupReadOnce?,
        read: @escaping @Sendable (_ model: ModelInfo, _ readOnce: StartupReadOnce?) -> Numbers
    ) {
        self.loadsModelByModel = loadsModelByModel
        self.makeReadOnce = makeReadOnce
        self.read = read
    }
}

extension ProviderLoopConfig {
    /// This configuration as if the start command had read `numbers` itself:
    /// a later availability window registers them and doesn't read again.
    public func registering(_ numbers: RegistrationRead.Numbers) -> ProviderLoopConfig {
        var registered = self
        registered.models = models.map { model in
            var model = model
            model.weightHash = numbers.hashes[model.id]
            return model
        }
        registered.modelHashes = numbers.hashes
        registered.modelHashFingerprints = numbers.fingerprints
        registered.registrationRead = nil
        return registered
    }
}
