// Copyright © 2026 Eigen Labs.

import Crypto
import Foundation
import ProviderCoreFoundation
import os

/// Proves that the model a local load built holds the bytes its digest names.
///
/// `read` reads every integrity file of the model once and registers them
/// (`VerifiedWeightRegistry`), as the coordinator-connected provider does: a
/// weight load then checks each chunk against that read in the buffer it loads
/// it into, so a file changed since the read fails the load or does not reach
/// the model. `hashAfterLoad` takes the same hash again. For a weight file that
/// the load reports it read that way (`WeightLoadObserver`) it uses the digest
/// of the first read; it reads every other file again: configuration, tokenizer
/// and templates, a weight file the load did not read, and every weight file of
/// a load that reports none (its own loader, mapped weights, a table left on
/// disk). A file added or removed changes the hash either way.
///
/// The files stay registered while this value lives. The slot keeps it, so a
/// part loaded later (an inline draft head) is checked the same way.
final class VerifiedLocalLoad: Sendable {
    /// On unless exactly `0`, which reads every file in full before and after
    /// the load instead.
    static let environmentKey = "DARKBLOOM_LOCAL_VERIFIED_LOAD"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[environmentKey] != "0"
    }

    let directory: URL
    private let registration: VerifiedWeightRegistry.Registration
    private let checked = os.OSAllocatedUnfairLock(initialState: Set<String>())

    private init(directory: URL, registration: VerifiedWeightRegistry.Registration) {
        self.directory = directory
        self.registration = registration
    }

    /// Nil when a file cannot be read. `early` is this read, already done
    /// (`StartupWeightReading`). `kept`: the weights the load may take from
    /// this read (`openHeldWeights`).
    static func read(
        directory: URL, mode: VerifiedReadMode? = nil, priority: TaskPriority = .utility,
        early: VerifiedWeightFiles? = nil, kept: HeldWeightNames.Filter? = nil
    ) async -> VerifiedLocalLoad? {
        if let early {
            return VerifiedLocalLoad(
                directory: directory, registration: VerifiedWeightRegistry.shared.register(early))
        }
        return await Task.detached(priority: priority) {
            VerifiedReadMode.$kept.withValue(kept) {
                VerifiedWeightFiles.read(snapshotDir: directory, mode: mode)
            }.map {
                VerifiedLocalLoad(
                    directory: directory, registration: VerifiedWeightRegistry.shared.register($0))
            }
        }.value
    }

    /// The model's digest as `read` found it.
    var digest: String { registration.files.digest }

    /// Lets the load take the weights kept from the read, now that the caller
    /// accepts the model by `digest`.
    func openHeldWeights(accepted digest: String) { registration.files.openHeldWeights(accepted: digest) }

    /// Frees weights kept from the read that no load took. False when there
    /// were none.
    func dropHeldWeights() -> Bool { registration.files.dropHeldWeights() }

    /// The files a load read through their verified sources.
    func didLoad(_ files: [URL]) {
        let names = files.compactMap { registration.files.verifiedName(of: $0) }
        checked.withLock { $0.formUnion(names) }
    }

    /// The model's digest after the load; nil when a file cannot be read.
    func hashAfterLoad(modelID: String) async -> String? {
        let files = registration.files
        let names = checked.withLock { $0 }
        let hash = await Task.detached(priority: .utility) { [directory] in
            WeightHasher.computeHash(snapshotDir: directory, modelID: modelID) { url in
                files.verifiedName(of: url).flatMap { names.contains($0) ? files.sha256(named: $0) : nil }
            }
        }.value
        // Descriptors, chunk copies and cached files; a later read opens and checks again.
        files.releaseUntilNextRead()
        return hash
    }

    /// Tests only: force the digest of a load that needs none, and act between
    /// its steps.
    struct TestHooks: Sendable {
        var readMode: VerifiedReadMode?
        /// The weights the read keeps, in a mode that holds them.
        var kept: HeldWeightNames.Filter?
        var afterRead: @Sendable (URL) throws -> Void = { _ in }
        var afterWeights: @Sendable (URL) -> Void = { _ in }
    }
}
