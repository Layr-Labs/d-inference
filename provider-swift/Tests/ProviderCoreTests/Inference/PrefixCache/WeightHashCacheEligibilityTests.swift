import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import Testing

@testable import ProviderCore

private final class CacheHashStubLanguageModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }

    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct CacheHashStubProcessorError: Error {}

private struct CacheHashStubProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput {
        throw CacheHashStubProcessorError()
    }
}

/// What the last weight read returned, for as long as somebody else holds it.
private final class LastRead: @unchecked Sendable {
    private let lock = NSLock()
    private weak var last: VerifiedWeightFiles?
    var files: VerifiedWeightFiles? {
        get { lock.withLock { last } }
        set { lock.withLock { last = newValue } }
    }
}

/// A catalog whose cached entry a forced refresh replaces.
private actor RefreshingCatalog: SpecDecCatalogLooking {
    private var cached: CatalogModel?
    private let refreshed: CatalogModel?
    private(set) var refreshes = 0

    init(cached: CatalogModel?, refreshed: CatalogModel?) {
        self.cached = cached
        self.refreshed = refreshed
    }

    private func entry(_ id: String) -> CatalogModel? { cached?.id == id ? cached : nil }

    func cachedModel(id: String) -> CatalogModel? { entry(id) }

    func model(id: String) async throws -> CatalogModel? { entry(id) }

    func freshModel(id: String) async throws -> CatalogModel? {
        refreshes += 1
        cached = refreshed
        return entry(id)
    }
}

// Every serving load reads its weights in full once, checks the digest against
// the accepted digests and registers the files, so the load and every later
// load of its parts read only verified bytes
// (`ProviderLoop+LoadedWeightVerification`, `VerifiedWeightFiles`). These cases
// drive that policy with real snapshot files and a stub container;
// `TinyModelLoadTests` runs it through a real load.
@Suite("Loaded weight verification")
struct WeightHashCacheEligibilityTests {
    private static let modelID = "test/cache-hash-model"

    private func makeLoop(
        modelHash: String? = "stale-observable-hash",
        catalog: (any SpecDecCatalogLooking)? = RefreshingCatalog(cached: nil, refreshed: nil)
    ) async throws -> ProviderLoop {
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/ignored",
            hardware: HardwareInfo(
                machineModel: "Mac16,5",
                chipName: "Apple M4 Max",
                chipFamily: .m4,
                chipTier: .max,
                memoryGb: 128,
                memoryAvailableGb: 124,
                cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40,
                memoryBandwidthGbs: 546),
            models: [ModelInfo(
                id: Self.modelID,
                modelType: "gpt_oss",
                sizeBytes: 1,
                estimatedMemoryGb: 1,
                weightHash: modelHash)],
            config: ProviderConfig(
                provider: ProviderSettings(name: "cache-hash-test", memoryReserveGB: 1),
                backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 1),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)),
            modelHashes: modelHash.map { [Self.modelID: $0] } ?? [:])
        let loop = try ProviderLoop(config: config, attestationSigner: nil)
        // No catalog fetch leaves this process unless a case supplies one.
        await loop.setSpecDecFunnelForTesting(SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: catalog))
        return loop
    }

    private func makeSnapshot(_ label: String, weights: String = "weights-before") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-hash-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"model_type":"gpt_oss"}"#.utf8)
            .write(to: root.appendingPathComponent("config.json"))
        try Data(weights.utf8)
            .write(to: root.appendingPathComponent("model.safetensors"))
        return root
    }

    private func makeNewcomer() -> EngineV2NewcomerBox {
        EngineV2NewcomerBox(ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: Self.modelID),
                model: CacheHashStubLanguageModel(),
                processor: CacheHashStubProcessor(),
                tokenizer: StubBridgeTokenizer()
            )))
    }

    private func catalogModel(weightHash: String?) -> CatalogModel {
        CatalogModel(id: Self.modelID, s3Name: "cache-hash", displayName: "Cache hash", sizeGb: 1,
                     weightHash: weightHash)
    }

    /// Same-length bytes over the snapshot's weights, with their time restored.
    private func rewriteWeightsKeepingSizeAndTime(_ snapshot: URL, with weights: String) throws {
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(
            snapshot.appendingPathComponent("model.safetensors"), with: Data(weights.utf8))
    }

    /// The catalog manifest a publisher writes for `snapshot`, with `renamed`
    /// giving the catalog name of a file the snapshot holds under another.
    private func catalogManifest(for snapshot: URL, renamed: [String: String] = [:]) throws -> ModelManifest {
        try ModelLoadingFixtures.catalogManifest(modelID: Self.modelID, snapshot: snapshot, renamed: renamed)
    }

    /// A snapshot with a quantized configuration and tensors of its own.
    private func makeQuantizedSnapshot(_ label: String, bits: Int) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-hash-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"model_type":"gpt_oss","quantization":{"group_size":64,"bits":\#(bits)}}"#.utf8)
            .write(to: root.appendingPathComponent("config.json"))
        try MLX.save(arrays: ["w": MLXArray((0 ..< 64).map { Float($0 * bits) })],
                     url: root.appendingPathComponent("model.safetensors"))
        return root
    }

    private func quantizationBits(_ data: Data) throws -> Int? {
        try JSONDecoder().decode(BaseConfiguration.self, from: data).quantization?.bits
    }

    /// Marks the entry at `url` itself (not a link's target) hidden, as
    /// `chflags -h hidden` does: directory enumeration skips it, a path open does not.
    private func hide(_ url: URL) throws {
        guard lchflags(url.path, UInt32(UF_HIDDEN)) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A snapshot laid out as the Hugging Face cache lays it out: names that
    /// link into a blob store, a nested weight file and a file outside the
    /// integrity set.
    private func makeLinkedSnapshot(_ label: String) throws -> (root: URL, snapshot: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-hash-\(label)-\(UUID().uuidString)", isDirectory: true)
        let blobs = root.appendingPathComponent("blobs", isDirectory: true)
        let snapshot = root.appendingPathComponent("snapshots/rev", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: snapshot.appendingPathComponent("vision"), withIntermediateDirectories: true)
        try Data("linked-weights".utf8).write(to: blobs.appendingPathComponent("weights-blob"))
        try FileManager.default.createSymbolicLink(
            at: snapshot.appendingPathComponent("model.safetensors"),
            withDestinationURL: blobs.appendingPathComponent("weights-blob"))
        try Data(#"{"model_type":"gpt_oss"}"#.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data("vision-weights".utf8).write(to: snapshot.appendingPathComponent("vision/tower.safetensors"))
        try Data("notes".utf8).write(to: snapshot.appendingPathComponent("README.md"))
        return (root, snapshot)
    }

    @Test("the verified read gives the weight hasher's digest")
    func verifiedReadDigestIsTheWeightHashersDigest() throws {
        let (root, snapshot) = try makeLinkedSnapshot("digest")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try #require(VerifiedWeightFiles.read(snapshotDir: snapshot))
        #expect(files.digest == WeightHasher.computeHash(snapshotDir: snapshot))
        for mode in [
            VerifiedReadMode(workers: 1, readsAhead: false, cached: false), .plain, .fast,
        ] {
            let other = try #require(VerifiedWeightFiles.read(snapshotDir: snapshot, mode: mode))
            #expect(other.digest == files.digest && other.entries == files.entries)
        }
        #expect(VerifiedWeightFiles.read(snapshotDir: root.appendingPathComponent("missing")) == nil)
    }

    @Test("every read reads the bytes: a same-size edit with its time restored changes the digest")
    func readsBytesNotMetadata() async throws {
        let path = try makeSnapshot("metadata")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop(modelHash: nil)
        let before = try #require(try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path))
        #expect(await loop.hasVerifiedWeightFilesForTesting(Self.modelID))
        try rewriteWeightsKeepingSizeAndTime(path, with: "weights-after!")
        let after = try #require(try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path))
        #expect(after != before)
        #expect(after == WeightHasher.computeHash(snapshotDir: path))
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("the pre-load read must be an accepted digest")
    func preLoadReadMustBeAccepted() async throws {
        let path = try makeSnapshot("accepted")
        defer { try? FileManager.default.removeItem(at: path) }
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))

        // The registered digest of the resolved revision is accepted.
        let registered = try await makeLoop(modelHash: digest)
        #expect(await registered.acceptedWeightDigests(modelId: Self.modelID) == [digest])
        try await registered.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest)

        // Another digest, or no readable digest, fails as a recorded load
        // failure, and registers no files.
        let other = try await makeLoop()
        for read in [digest, nil] {
            do {
                try await other.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: read)
                Issue.record("an unaccepted read was accepted")
            } catch {
                // The ordinary load failure: transient to the coordinator, which reroutes.
                #expect(ProviderLoop.loadErrorStatusCode(for: error) == 503)
            }
            #expect(await other.modelLoadingLastLoadError()?.model == Self.modelID)
        }
        await #expect(throws: InferenceError.self) {
            _ = try await other.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        }
        #expect(!(await other.hasVerifiedWeightFilesForTesting(Self.modelID)))

        // A model with no accepted digest passes.
        let unregistered = try await makeLoop(modelHash: nil)
        #expect(await unregistered.acceptedWeightDigests(modelId: Self.modelID).isEmpty)
        try await unregistered.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest)
    }

    /// A start may keep the weights its read hashed (`HeldWeightTensors`). A
    /// damaged file is refused as without that, and nothing of the refused
    /// read stays kept.
    @Test("a damaged file is refused though its weights were kept, and none of them stay",
          arguments: ["none", "tensor", "name", "length"])
    func damagedFileKeepsNothing(damage: String) async throws {
        let path = try makeSnapshot("kept")
        defer { try? FileManager.default.removeItem(at: path) }
        let weights = path.appendingPathComponent("model.safetensors")
        let header = Data(#"{"w":{"dtype":"U8","shape":[40000],"data_offsets":[0,40000]}}"#.utf8)
        var length = UInt64(header.count).littleEndian
        var bytes = withUnsafeBytes(of: &length) { Data($0) } + header + Data(repeating: 5, count: 40_000)
        try bytes.write(to: weights)
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))
        switch damage {
        case "tensor": bytes[8 + header.count + 20_000] ^= 1
        case "name": bytes[10] ^= 1
        case "length": bytes[0] ^= 1
        default: break
        }
        try bytes.write(to: weights)

        let loop = try await makeLoop(catalog: RefreshingCatalog(
            cached: catalogModel(weightHash: digest), refreshed: catalogModel(weightHash: digest)))
        let read = LastRead()
        await loop.setLoadWeightReaderForTesting { directory, _ in
            var mode = VerifiedReadMode.fast
            mode.holds = true
            let kept: HeldWeightNames.Filter = { _, _ in true }
            let files = VerifiedReadMode.$kept.withValue(kept) {
                VerifiedWeightFiles.read(snapshotDir: directory, mode: mode)
            }
            read.files = files
            return files
        }
        if damage == "none" {
            #expect(try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path) == digest)
            #expect(read.files?.dropHeldWeights() == true, "nothing was kept, so the other cases show nothing")
            await loop.dropVerifiedWeights(Self.modelID)
        } else {
            await #expect(throws: InferenceError.self) {
                _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
            }
            #expect(await loop.modelLoadingLastLoadError()?.message.contains("match no accepted digest") == true)
            #expect(!(await loop.hasVerifiedWeightFilesForTesting(Self.modelID)))
        }
        // The task that read may let go of its result a moment after it returned it.
        for _ in 0 ..< 500 where read.files != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(read.files == nil, "the read and what it kept are still there")
    }

    @Test("a newer catalog revision is accepted after one catalog refresh")
    func catalogRefreshAcceptsNewRevision() async throws {
        let path = try makeSnapshot("catalog")
        defer { try? FileManager.default.removeItem(at: path) }
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))
        let catalog = RefreshingCatalog(
            cached: catalogModel(weightHash: "old-catalog-digest"),
            refreshed: catalogModel(weightHash: digest.uppercased()))
        let loop = try await makeLoop(catalog: catalog)
        #expect(await loop.acceptedWeightDigests(modelId: Self.modelID)
            == ["stale-observable-hash", "old-catalog-digest"])
        try await loop.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest)
        #expect(await catalog.refreshes == 1)
        #expect(await loop.acceptedWeightDigests(modelId: Self.modelID).contains(digest))
    }

    @Test("while registered, tensors read later fail if their bytes changed after the verified read")
    func registeredReadsAreBoundToTheVerifiedBytes() async throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let path = try makeSnapshot("bound")
        defer { try? FileManager.default.removeItem(at: path) }
        let weights = path.appendingPathComponent("model.safetensors")
        try MLX.save(arrays: ["w": MLXArray((0 ..< 64).map(Float.init))], url: weights)
        let tower = path.appendingPathComponent("tower.safetensors")
        try MLX.save(arrays: ["t": MLXArray((0 ..< 64).map(Float.init))], url: tower)
        let head = path.appendingPathComponent("head.safetensors")
        try MLX.save(arrays: ["h": MLXArray((0 ..< 64).map(Float.init))], url: head)
        let loop = try await makeLoop(modelHash: nil)
        let digest = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)

        // Unchanged bytes load through the verified reader.
        #expect(try WeightFileSources.source(for: weights) != nil)
        let loaded = try loadArrays(url: weights)
        #expect(loaded["w"]?.asArray(Float.self) == (0 ..< 64).map(Float.init))

        // An absent optional file reads as missing, not as a refusal.
        let generation = path.appendingPathComponent("generation_config.json")
        #expect(throws: CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: generation.path])) {
            _ = try WeightFileSources.source(for: generation)
        }
        #expect((try? weightFileContents(of: generation)) == nil)
        #expect(await loop.verifiedWeightReadFailure(Self.modelID) == nil)

        // The same name, size and time with other tensor bytes: a part loaded
        // later (a lazily built tower, an MTP head) fails at evaluation, and
        // the refusal is the load failure the provider reports.
        var edited = try Data(contentsOf: tower)
        edited[edited.count - 1] ^= 0x01
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(tower, with: edited)
        #expect(throws: (any Error).self) {
            try withError { error in
                let arrays = try loadArrays(url: tower)
                eval(Array(arrays.values))
                try error.check()
            }
        }
        #expect(await loop.verifiedWeightReadFailure(Self.modelID) != nil)

        // A file added to the snapshot after the read is refused, whatever its
        // name; a file outside every registered snapshot reads as before.
        let added = path.appendingPathComponent("extra.safetensors")
        try Data("extra".utf8).write(to: added)
        let notes = path.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: notes)
        for file in [added, notes] {
            #expect(throws: VerifiedWeightFileError.unverified(path: file.path)) {
                _ = try WeightFileSources.source(for: file)
            }
        }
        #expect(try WeightFileSources.source(for: FileManager.default.temporaryDirectory
            .appendingPathComponent("elsewhere.safetensors")) == nil)

        // The load kept the first file's only chunk as a verified copy, so a
        // change is not seen; completing the load frees the copy and the
        // descriptor, and the next read reopens and checks the file again.
        var changed = try Data(contentsOf: weights)
        changed[changed.count - 1] ^= 0x01
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(weights, with: changed)
        #expect(try loadArrays(url: weights)["w"]?.asArray(Float.self) == (0 ..< 64).map(Float.init))
        _ = await loop.publishLoadedWeights(modelId: Self.modelID, digest: digest)
        #expect(try loadArrays(url: head)["h"]?.asArray(Float.self) == (0 ..< 64).map(Float.init))
        #expect(throws: (any Error).self) {
            try withError { error in
                eval(Array(try loadArrays(url: weights).values))
                try error.check()
            }
        }

        // Unload drops the registration: the file is read from disk again.
        await loop.dropVerifiedWeights(Self.modelID)
        #expect(!(await loop.hasVerifiedWeightFilesForTesting(Self.modelID)))
        #expect(try WeightFileSources.source(for: weights) == nil)
        #expect(try WeightFileSources.source(for: added) == nil)
    }

    @Test("the verified read takes block digests of a snapshot's per-layer n-gram tables")
    func nGramTableRowsGetBlockDigests() async throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let path = try makeSnapshot("ngram")
        defer { try? FileManager.default.removeItem(at: path) }
        let table = "language_model.model.layers.0.ple.ple_embedding.ngram_embedding.shards.0"
        let shardName = "model-00001-of-00001.safetensors"
        let shard = path.appendingPathComponent(shardName)
        try MLX.save(
            arrays: [
                "\(table).weight": MLXArray((0 ..< 40_000).map(UInt32.init), [2000, 20]),
                "\(table).scales": MLXArray.ones([2000, 4], dtype: .bfloat16),
                "\(table).biases": MLXArray.zeros([2000, 4], dtype: .bfloat16),
                "model.norm.weight": MLXArray.ones([64]),
            ], url: shard)
        let weightMap = [
            "\(table).weight", "\(table).scales", "\(table).biases", "model.norm.weight",
        ].reduce(into: [String: String]()) { $0[$1] = shardName }
        try JSONSerialization.data(withJSONObject: ["weight_map": weightMap])
            .write(to: path.appendingPathComponent("model.safetensors.index.json"))
        let ranges = try #require(
            try Qwen4ExpPLETableRanges.byteRanges(inSnapshot: path)[shardName])
        #expect(ranges.count == 3)

        let loop = try await makeLoop(modelHash: nil)
        _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        let source = try #require(
            try WeightFileSources.source(for: shard) as? any WeightFileDigestSource)
        for range in ranges { #expect(source.chunkDigests.blocks.covers(range)) }
        let other = try #require(
            try WeightFileSources.source(for: path.appendingPathComponent("model.safetensors"))
                as? any WeightFileDigestSource)
        #expect(other.chunkDigests.blocks.isEmpty)
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("a snapshot linked into a blob store reads by its own names, on a cold load and a reload")
    func linkedSnapshotReadsAreBound() async throws {
        let (root, snapshot) = try makeLinkedSnapshot("linked")
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = try catalogManifest(for: snapshot)
        let loop = try await makeLoop(modelHash: nil, catalog: ManifestCatalog(manifest))
        for _ in 0 ..< 2 {
            let digest = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: snapshot)
            #expect(digest == manifest.aggregateSHA256)
            for name in ["model.safetensors", "vision/tower.safetensors", "vision/../model.safetensors"] {
                #expect(try WeightFileSources.source(for: snapshot.appendingPathComponent(name)) != nil)
            }
            #expect(try weightFileContents(of: snapshot.appendingPathComponent("model.safetensors"))
                == Data("linked-weights".utf8))
            // A link target names no file of the snapshot: the blob store's
            // path selects no verified reader, and a file the read skipped is refused.
            #expect(try WeightFileSources.source(for: root.appendingPathComponent("blobs/weights-blob")) == nil)
            let readme = snapshot.appendingPathComponent("README.md")
            #expect(throws: VerifiedWeightFileError.unverified(path: readme.path)) {
                _ = try WeightFileSources.source(for: readme)
            }
        }
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("a weight load of a registered directory or a folder in it chooses from the verified files")
    func registeredSnapshotGivesTheVerifiedFiles() async throws {
        let (root, snapshot) = try makeLinkedSnapshot("snapshot")
        defer { try? FileManager.default.removeItem(at: root) }
        let loop = try await makeLoop(modelHash: nil)
        #expect(try WeightFileSnapshots.snapshot(for: snapshot) == nil)
        _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: snapshot)

        let verified = try #require(try WeightFileSnapshots.snapshot(for: snapshot))
        #expect(verified.fileNames == ["config.json", "model.safetensors", "vision/tower.safetensors"])
        let source = try verified.source(named: "model.safetensors")
        var bytes = Data(count: source.byteCount)
        try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 0) }
        #expect(bytes == Data("linked-weights".utf8))
        // The link's target is the file the read measured; the path is checked against it.
        var status = stat()
        #expect(stat(root.appendingPathComponent("blobs/weights-blob").path, &status) == 0)
        #expect((source as? any WeightFileDigestSource)?.measuredFile == WeightFileIdentity(status))
        #expect(throws: (any Error).self) { _ = try verified.source(named: "README.md") }

        // A folder in the snapshot sees its own files, named below it.
        let vision = try #require(try WeightFileSnapshots.snapshot(for: snapshot.appendingPathComponent("vision")))
        #expect(vision.fileNames == ["tower.safetensors"])
        // A file added after the read is not offered, and the folders above the
        // snapshot and the blob store are not registered.
        try Data("added".utf8).write(to: snapshot.appendingPathComponent("model-added.safetensors"))
        #expect(try WeightFileSnapshots.snapshot(for: snapshot)?.fileNames.contains("model-added.safetensors") == false)
        #expect(try WeightFileSnapshots.snapshot(for: snapshot.deletingLastPathComponent()) == nil)
        #expect(try WeightFileSnapshots.snapshot(for: root.appendingPathComponent("blobs")) == nil)

        await loop.dropVerifiedWeights(Self.modelID)
        #expect(try WeightFileSnapshots.snapshot(for: snapshot) == nil)
    }

    @Test("a path in snapshots nested in one another is read only when both verified the same bytes")
    func nestedSnapshotsMustAgree() async throws {
        let outer = try makeSnapshot("outer")
        defer { try? FileManager.default.removeItem(at: outer) }
        let inner = outer.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let shared = inner.appendingPathComponent("model.safetensors")
        try Data("weights-outer".utf8).write(to: shared)
        let loop = try await makeLoop(modelHash: nil)
        _ = try await loop.readVerifiedWeights(modelId: "\(Self.modelID)-outer", modelPath: outer)
        #expect(try weightFileContents(of: shared) == Data("weights-outer".utf8))

        // The file changes, and a second model registers the nested folder: its
        // read verified other bytes for the path than the outer snapshot did.
        try Data("weights-inner".utf8).write(to: shared)
        _ = try await loop.readVerifiedWeights(modelId: "\(Self.modelID)-inner", modelPath: inner)
        #expect(throws: VerifiedWeightFileError.unverified(path: shared.path)) {
            _ = try WeightFileSources.source(for: shared)
        }
        // A load of the nested folder still reads its own snapshot's verified bytes.
        let nested = try #require(try WeightFileSnapshots.snapshot(for: inner))
        let source = try nested.source(named: "model.safetensors")
        var bytes = Data(count: source.byteCount)
        try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 0) }
        #expect(bytes == Data("weights-inner".utf8))
        await loop.dropVerifiedWeights("\(Self.modelID)-inner")
        await loop.dropVerifiedWeights("\(Self.modelID)-outer")
    }

    @Test("two registered snapshots are each read from their own verified files, in either load order")
    func twoSnapshotsReadTheirOwnFiles() async throws {
        let eight = try makeQuantizedSnapshot("eight", bits: 8)
        let four = try makeQuantizedSnapshot("four", bits: 4)
        defer { for path in [eight, four] { try? FileManager.default.removeItem(at: path) } }
        let expected = [eight: 8, four: 4]
        for order in [[eight, four], [four, eight]] {
            let loop = try await makeLoop(modelHash: nil)
            for (index, path) in order.enumerated() {
                _ = try await loop.readVerifiedWeights(modelId: "\(Self.modelID)-\(index)", modelPath: path)
            }
            for path in order {
                let bits = try #require(expected[path])
                #expect(try quantizationBits(weightFileContents(of: path.appendingPathComponent("config.json"))) == bits)
                let tensor = try loadArrays(url: path.appendingPathComponent("model.safetensors"))["w"]
                #expect(tensor?.asArray(Float.self) == (0 ..< 64).map { Float($0 * bits) })
                let captured = try VerifiedModelArtifacts.captureVerified(from: path)
                #expect(try quantizationBits(captured.requiredBytes(for: "config.json")) == bits)
            }
            for index in order.indices { await loop.dropVerifiedWeights("\(Self.modelID)-\(index)") }
        }
    }

    @Test("a link into another registered snapshot is read as this snapshot's own file")
    func linkIntoAnotherSnapshotIsThisSnapshotsFile() async throws {
        let eight = try makeQuantizedSnapshot("eight", bits: 8)
        let four = try makeQuantizedSnapshot("four", bits: 4)
        defer { for path in [eight, four] { try? FileManager.default.removeItem(at: path) } }
        let published = try catalogManifest(for: eight)
        let loop = try await makeLoop(modelHash: nil)
        _ = try await loop.readVerifiedWeights(modelId: "\(Self.modelID)-four", modelPath: four)

        // A hidden link in the 8-bit snapshot to the 4-bit snapshot's verified
        // weights: the read skips it, so a load that opens it is refused, and
        // the 4-bit snapshot's reader is never handed out for it.
        let alias = eight.appendingPathComponent("model-alias.safetensors")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: four.appendingPathComponent("model.safetensors"))
        try hide(alias)
        _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: eight)
        #expect(throws: VerifiedWeightFileError.unverified(path: alias.path)) {
            _ = try WeightFileSources.source(for: alias)
        }
        #expect(throws: (any Error).self) { _ = try loadArrays(url: alias) }
        #expect(await loop.verifiedWeightReadFailure(Self.modelID) != nil)

        // Unhidden, the link is measured as the 8-bit snapshot's file: its
        // bytes enter that read's digest, which is then not the catalog's.
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: four.appendingPathComponent("model.safetensors"))
        let checked = try await makeLoop(modelHash: published.aggregateSHA256, catalog: ManifestCatalog(published))
        await #expect(throws: InferenceError.self) {
            _ = try await checked.readVerifiedWeights(modelId: Self.modelID, modelPath: eight)
        }
        #expect(!(await checked.hasVerifiedWeightFilesForTesting(Self.modelID)))
        await loop.dropVerifiedWeights(Self.modelID)
        await loop.dropVerifiedWeights("\(Self.modelID)-four")
    }

    @Test("renamed files with hidden links under their names keep the digest but fail the catalog names")
    func renamedFilesBehindHiddenLinksAreRefused() async throws {
        let eight = try makeQuantizedSnapshot("eight", bits: 8)
        let four = try makeQuantizedSnapshot("four", bits: 4)
        defer { for path in [eight, four] { try? FileManager.default.removeItem(at: path) } }
        let manifest = try catalogManifest(for: eight)

        // The 8-bit files kept as .bin (still measured, in the same order), with
        // hidden links under the original names into the 4-bit snapshot.
        for (name, kept) in [("config.json", "config.bin"), ("model.safetensors", "model.bin")] {
            try FileManager.default.moveItem(at: eight.appendingPathComponent(name), to: eight.appendingPathComponent(kept))
            let link = eight.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: four.appendingPathComponent(name))
            try hide(link)
        }
        let files = try #require(VerifiedWeightFiles.read(snapshotDir: eight))
        #expect(files.digest == manifest.aggregateSHA256)
        #expect(ProviderLoop.catalogNameMismatch(files.entries, manifest: manifest) == "config.bin")

        // Both load orders: the catalog names refuse the load, and while the
        // read is registered its hidden names never read the 4-bit bytes.
        for fourFirst in [true, false] {
            let loop = try await makeLoop(modelHash: manifest.aggregateSHA256, catalog: ManifestCatalog(manifest))
            let unchecked = try await makeLoop(modelHash: nil)
            if fourFirst { _ = try await unchecked.readVerifiedWeights(modelId: "\(Self.modelID)-four", modelPath: four) }
            await #expect(throws: InferenceError.self) {
                _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: eight)
            }
            #expect(await loop.modelLoadingLastLoadError()?.model == Self.modelID)
            _ = try await unchecked.readVerifiedWeights(modelId: Self.modelID, modelPath: eight)
            if !fourFirst { _ = try await unchecked.readVerifiedWeights(modelId: "\(Self.modelID)-four", modelPath: four) }
            for name in ["config.json", "model.safetensors"] {
                let link = eight.appendingPathComponent(name)
                #expect(throws: VerifiedWeightFileError.unverified(path: link.path)) {
                    _ = try weightFileContents(of: link)
                }
            }
            #expect(throws: VerifiedWeightFileError.unverified(path: eight.appendingPathComponent("config.json").path)) {
                _ = try VerifiedModelArtifacts.captureVerified(from: eight)
            }
            await unchecked.dropVerifiedWeights(Self.modelID)
            await unchecked.dropVerifiedWeights("\(Self.modelID)-four")
        }
    }

    @Test("a configuration retargeted after the read is read at construction as the verified one")
    func constructionReadsTheVerifiedConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-hash-retarget-\(UUID().uuidString)", isDirectory: true)
        let snapshot = root.appendingPathComponent("snapshot", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blobs = [8: root.appendingPathComponent("config-8"), 4: root.appendingPathComponent("config-4")]
        for (bits, blob) in blobs {
            try Data(#"{"model_type":"gpt_oss","quantization":{"group_size":64,"bits":\#(bits)}}"#.utf8).write(to: blob)
        }
        let config = snapshot.appendingPathComponent("config.json")
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: try #require(blobs[8]))
        let generation = snapshot.appendingPathComponent("generation_config.json")
        try Data(#"{"eos_token_id":7}"#.utf8).write(to: generation)
        try MLX.save(arrays: ["w": MLXArray((0 ..< 8).map(Float.init))], url: snapshot.appendingPathComponent("model.safetensors"))
        let loop = try await makeLoop(modelHash: nil)
        let digest = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: snapshot)

        // The 4-bit configuration and other stop ids behind the same names after the read.
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: try #require(blobs[4]))
        try Data(#"{"eos_token_id":9}"#.utf8).write(to: generation, options: .atomic)
        #expect(try quantizationBits(weightFileContents(of: config)) == 8)
        #expect(try quantizationBits(VerifiedModelArtifacts.captureVerified(from: snapshot)
            .requiredBytes(for: "config.json")) == 8)
        #expect(ModelEOSPolicy.artifactEOSTokenIds(modelDirectory: snapshot) == [7])

        // Once the load completes, a later read reopens the name and checks
        // it: the 4-bit bytes are refused, never decoded.
        _ = await loop.publishLoadedWeights(modelId: Self.modelID, digest: digest)
        #expect((try? weightFileContents(of: config)).flatMap { try? quantizationBits($0) } == nil)
        #expect(ModelEOSPolicy.artifactEOSTokenIds(modelDirectory: snapshot) == nil)
        await loop.dropVerifiedWeights(Self.modelID)
        #expect(try quantizationBits(weightFileContents(of: config)) == 4)
    }

    @Test("the verified files must carry their catalog names; unchecked names refuse a model with an accepted digest")
    func catalogNamesBindTheDigest() async throws {
        let path = try makeSnapshot("names")
        defer { try? FileManager.default.removeItem(at: path) }
        let manifest = try catalogManifest(for: path)
        let named = try await makeLoop(modelHash: nil, catalog: ManifestCatalog(manifest))
        #expect(try await named.readVerifiedWeights(modelId: Self.modelID, modelPath: path) == manifest.aggregateSHA256)
        await named.dropVerifiedWeights(Self.modelID)

        // Same bytes and order under another name: the digest matches, the names do not.
        let renamed = try catalogManifest(for: path, renamed: ["config.json": "config.bin"])
        #expect(ProviderLoop.catalogNameMismatch(
            try #require(VerifiedWeightFiles.read(snapshotDir: path)).entries, manifest: renamed) == "config.bin")
        let refused = try await makeLoop(modelHash: nil, catalog: ManifestCatalog(renamed))
        await #expect(throws: InferenceError.self) {
            _ = try await refused.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        }

        // No catalog answer, for a model with no accepted digest: the files still load verified, with no digest.
        let unreachable = try await makeLoop(modelHash: nil, catalog: ManifestCatalog(manifest, reachable: false))
        #expect(try await unreachable.readVerifiedWeights(modelId: Self.modelID, modelPath: path) == nil)
        #expect(await unreachable.hasVerifiedWeightFilesForTesting(Self.modelID))
        await unreachable.dropVerifiedWeights(Self.modelID)

        // A model with an accepted digest is routed by it, so names that cannot be checked refuse its load:
        // with no catalog answer, or with another revision's manifest.
        let other = try makeSnapshot("names-other", weights: "weights-after")
        defer { try? FileManager.default.removeItem(at: other) }
        let otherRevision = try catalogManifest(for: other)
        for catalog in [ManifestCatalog(manifest, reachable: false), ManifestCatalog(otherRevision)] {
            let pinned = try await makeLoop(modelHash: manifest.aggregateSHA256, catalog: catalog)
            await #expect(throws: InferenceError.self) {
                _ = try await pinned.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
            }
            #expect(await !pinned.hasVerifiedWeightFilesForTesting(Self.modelID))
            #expect(await pinned.modelLoadingLastLoadError()?.model == Self.modelID)
        }
        let pinned = try await makeLoop(modelHash: manifest.aggregateSHA256, catalog: ManifestCatalog(manifest))
        #expect(try await pinned.readVerifiedWeights(modelId: Self.modelID, modelPath: path) == manifest.aggregateSHA256)
        await pinned.dropVerifiedWeights(Self.modelID)

        // A catalog that keeps no manifest for the model leaves the digest as before.
        let unlisted = try await makeLoop(modelHash: nil, catalog: ManifestCatalog(nil))
        #expect(try await unlisted.readVerifiedWeights(modelId: Self.modelID, modelPath: path) == manifest.aggregateSHA256)
        await unlisted.dropVerifiedWeights(Self.modelID)
    }

    @Test("captured tokenizer and config bytes are the verified bytes")
    func capturedArtifactsAreTheVerifiedBytes() async throws {
        let path = try makeSnapshot("artifacts")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop(modelHash: nil)
        _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        let verified = try VerifiedModelArtifacts.captureVerified(from: path).requiredBytes(for: "config.json")

        // A same-size edit with its time restored: the verified bytes, or a refusal.
        let edited = Data(#"{"model_type":"gpt_osz"}"#.utf8)
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(path.appendingPathComponent("config.json"), with: edited)
        let captured = try? VerifiedModelArtifacts.captureVerified(from: path).requiredBytes(for: "config.json")
        #expect(captured == nil || captured == verified)
        // A tokenizer file added after the read was not verified.
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(path.appendingPathComponent("config.json"), with: verified)
        let added = path.appendingPathComponent("tokenizer_config.json")
        try Data("{}".utf8).write(to: added)
        #expect(throws: VerifiedWeightFileError.unverified(path: added.path)) {
            _ = try VerifiedModelArtifacts.captureVerified(from: path)
        }

        // Without a registered read the capture reads the directory.
        await loop.dropVerifiedWeights(Self.modelID)
        #expect(try VerifiedModelArtifacts.captureVerified(from: path).bytes(for: "tokenizer_config.json") == Data("{}".utf8))
    }

    @Test("a completed load publishes its digest")
    func completedLoadPublishesItsDigest() async throws {
        let path = try makeSnapshot("matching")
        defer { try? FileManager.default.removeItem(at: path) }
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))
        let loop = try await makeLoop(catalog: RefreshingCatalog(
            cached: catalogModel(weightHash: digest), refreshed: nil))
        let read = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        #expect(read == digest)
        // Nothing is published before the load completes.
        #expect(await loop.liveModelHashForTesting(Self.modelID) == "stale-observable-hash")
        #expect(await loop.publishLoadedWeights(modelId: Self.modelID, digest: read) == digest)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == digest)
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("an unreadable read of an unverified model serves cold without publishing")
    func unreadableUnverifiedModelServesCold() async throws {
        let path = try makeSnapshot("missing")
        try FileManager.default.removeItem(at: path)
        let loop = try await makeLoop(modelHash: nil)
        let read = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        #expect(read == nil)
        #expect(!(await loop.hasVerifiedWeightFilesForTesting(Self.modelID)))
        let newcomer = makeNewcomer()

        let verified = await loop.publishLoadedWeights(modelId: Self.modelID, digest: read)

        #expect(verified == nil)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == nil)
        #expect(await loop.modelHashForTesting(Self.modelID) == nil)
        #expect(await loop.isModelAdvertised(Self.modelID))
        #expect(await loop.advertisedModelWeightHashForTesting(Self.modelID) == nil)
        #expect(await loop.loadedModelHashesSnapshotForTesting()[Self.modelID] == nil)

        await loop.installModelSlotForTesting(
            modelId: Self.modelID,
            container: try #require(newcomer.container),
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            engineV2: makeInertStubBridge(modelId: Self.modelID).bridge)
        #expect(await loop.loadedModelHashesSnapshotForTesting()[Self.modelID] == "")
    }
}
