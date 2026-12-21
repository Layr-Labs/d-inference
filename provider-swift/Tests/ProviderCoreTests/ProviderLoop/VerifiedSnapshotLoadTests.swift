import Foundation
import MLX
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

// A load reads the weights of the snapshot its verified read measured, by the
// names that read gave them, even when the snapshot's folders change after the
// read. The tiny model loads through the real loader (see TinyModelLoadTests);
// the slot's embedding table shows which weights the model holds.

extension TinyModelLoadTests {
    @Suite("Verified snapshot binding")
    struct VerifiedSnapshotCases {
        /// The checkpoint a load verified, and the one a link puts in its
        /// place once that read is done.
        struct Replacement: Sendable, CustomTestStringConvertible {
            /// The verified checkpoint has a `model.safetensors.index.json`.
            let verifiedIndexed: Bool
            /// The weight file of the checkpoint the link points to.
            let weightFileName: String
            /// The linked checkpoint has an index.
            let indexed: Bool

            var testDescription: String {
                "verified \(verifiedIndexed ? "with" : "without") an index, "
                    + "replaced by \(weightFileName) \(indexed ? "with" : "without") an index"
            }
        }

        static let replacements: [Replacement] = [
            .init(verifiedIndexed: false, weightFileName: "model.safetensors", indexed: false),
            .init(verifiedIndexed: true, weightFileName: "model.safetensors", indexed: false),
            .init(verifiedIndexed: false, weightFileName: "model-00001-of-00001.safetensors", indexed: false),
            .init(verifiedIndexed: true, weightFileName: "model-00001-of-00001.safetensors", indexed: true),
            .init(verifiedIndexed: false, weightFileName: "model-00001-of-00001.safetensors", indexed: true),
        ]

        @Test(
            "A snapshots folder replaced by a link after the verified read leaves the verified weights in use",
            arguments: replacements)
        func parentFolderReplacedDuringTheLoad(_ replacement: Replacement) async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let verified = try TinyModelCheckpoint(seed: 31, indexed: replacement.verifiedIndexed)
            defer { verified.remove() }
            let other = try TinyModelCheckpoint(
                seed: 37, weightFileName: replacement.weightFileName, indexed: replacement.indexed)
            defer { other.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await verified.withModelCache {
                let modelID = verified.modelID
                let snapshot = try verified.resolvedSnapshot()
                let verifiedEmbedding = try embedding(inWeightsOf: snapshot)
                let otherEmbedding = try embedding(
                    inWeightsOf: other.snapshotsDirectory.appendingPathComponent(other.revision))
                #expect(verifiedEmbedding != otherEmbedding)

                // The other checkpoint's files under the verified revision's name.
                let replacementSnapshots = other.root.appendingPathComponent("replacement-snapshots")
                try FileManager.default.createDirectory(at: replacementSnapshots, withIntermediateDirectories: true)
                try FileManager.default.copyItem(
                    at: other.snapshotsDirectory.appendingPathComponent(other.revision),
                    to: replacementSnapshots.appendingPathComponent(verified.revision))

                // Once the verified read is registered and before any weight
                // loads, the model's snapshots folder becomes a link to them.
                let swaps = SwapCounter()
                let (loop, digest) = try await verifiedLoop(verified, sandbox: sandbox) { _ in
                    guard swaps.take() else { return }
                    try? replaceWithLink(verified.snapshotsDirectory, to: replacementSnapshots)
                }

                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(swaps.count == 1)
                #expect(try await loop.slotEmbeddingForTest(modelID) == verifiedEmbedding)
                #expect(await loop.liveModelHashForTesting(modelID) == digest)
                let signed = await loop.challengeModelHashes()
                #expect(signed.active == digest)
                #expect(signed.perModel == [modelID: digest])
                #expect(await loop.unloadModel(modelID))

                // A new load reads what the link points to now, which no
                // accepted digest names: it loads nothing and signs nothing.
                do {
                    try await loop.ensureModelLoaded(modelId: modelID)
                    Issue.record("a load of the linked checkpoint installed a slot")
                } catch {
                    #expect(ProviderLoop.loadErrorStatusCode(for: error) == 503)
                }
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                let refused = await loop.challengeModelHashes()
                #expect(refused.active == nil)
                #expect(refused.perModel.isEmpty)
            }
        }

        struct Unchanged: Sendable, CustomTestStringConvertible {
            let indexed: Bool
            let layout: TinyModelCheckpoint.Layout
            var testDescription: String {
                "\(layout == .sharedBlobs ? "shared-blob links" : "regular files") "
                    + "\(indexed ? "with" : "without") an index"
            }
        }

        @Test(
            "An unchanged checkpoint cold-loads and reloads its verified weights",
            arguments: [
                Unchanged(indexed: true, layout: .files),
                Unchanged(indexed: false, layout: .sharedBlobs),
                Unchanged(indexed: true, layout: .sharedBlobs),
            ])
        func unchangedCheckpointLoadsAndReloads(_ unchanged: Unchanged) async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 43, indexed: unchanged.indexed, layout: unchanged.layout)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let expected = try embedding(inWeightsOf: checkpoint.resolvedSnapshot())
                let (loop, digest) = try await verifiedLoop(checkpoint, sandbox: sandbox)
                for _ in 0..<2 {
                    try await loop.ensureModelLoaded(modelId: modelID)
                    #expect(try await loop.slotEmbeddingForTest(modelID) == expected)
                    let signed = await loop.challengeModelHashes()
                    #expect(signed.active == digest)
                    #expect(signed.perModel == [modelID: digest])
                    let bridge = try #require(await loop.slotBridgeForTesting(modelId: modelID))
                    await TinyGeneration.run(bridge: bridge, modelID: modelID).check()
                    #expect(await loop.unloadModel(modelID))
                }
            }
        }
    }
}

/// A loop whose model is registered with its digest and whose catalog serves
/// the checkpoint's manifest, as in `TinyModelLoadTests`.
private func verifiedLoop(
    _ checkpoint: TinyModelCheckpoint, sandbox: ModelLoadingSandbox,
    beforeModelLoad: (@Sendable (String) async -> Void)? = nil
) async throws -> (ProviderLoop, String) {
    var info = try checkpoint.scannedModelInfo()
    let snapshot = try checkpoint.resolvedSnapshot()
    let digest = try #require(WeightHasher.computeHash(snapshotDir: snapshot, modelID: checkpoint.modelID))
    info.weightHash = digest
    let loop = try await ModelLoadingFixtures.makeLoop(
        sandbox: sandbox, models: [info], modelHashes: [checkpoint.modelID: digest],
        beforeModelLoad: beforeModelLoad)
    try await ModelLoadingFixtures.publishCatalogManifests([checkpoint.modelID: snapshot], on: loop)
    return (loop, digest)
}

/// Moves `directory` aside and leaves a link to `target` in its place.
private func replaceWithLink(_ directory: URL, to target: URL) throws {
    let aside = directory.deletingLastPathComponent()
        .appendingPathComponent(directory.lastPathComponent + ".verified")
    try FileManager.default.moveItem(at: directory, to: aside)
    try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: target)
}

/// The embedding table saved in the weight file of `snapshot`, read from disk
/// before any load registers the snapshot.
private func embedding(inWeightsOf snapshot: URL) throws -> [Float] {
    let names = try FileManager.default.contentsOfDirectory(atPath: snapshot.path)
    let file = try #require(names.first { $0.hasSuffix(".safetensors") })
    let arrays = try MLX.loadArrays(url: snapshot.appendingPathComponent(file))
    let table = try #require(arrays[embeddingKey])
    return table.asType(.float32).asArray(Float.self)
}

private let embeddingKey = "model.embed_tokens.weight"

private final class SwapCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var swaps = 0
    var count: Int { lock.withLock { swaps } }
    /// True the first time only.
    func take() -> Bool {
        lock.withLock {
            swaps += 1
            return swaps == 1
        }
    }
}

private extension ProviderLoop {
    /// The embedding table of the model installed for `modelId`.
    func slotEmbeddingForTest(_ modelId: String) async throws -> [Float]? {
        guard let container = modelSlots[modelId]?.container else { return nil }
        return await container.perform { context in
            let parameters = Dictionary(uniqueKeysWithValues: context.model.parameters().flattened())
            return parameters[embeddingKey].map { $0.asType(.float32).asArray(Float.self) }
        }
    }
}
