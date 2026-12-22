import Crypto
import Foundation
@testable import ProviderCore
import ProviderCoreFoundation

/// A catalog-pinned Gemma assistant published into a private spec-dec store,
/// the verified route by which coordinator serving drafts with an external
/// assistant. `funnel` resolves it for `modelID` from the store alone (no
/// network); install it with `ProviderLoop.setSpecDecFunnelForTesting`.
struct CatalogAssistantFixture {
    let storeRoot: URL
    let directory: URL
    let funnel: SpecDecArtifactFunnel

    static func publish(modelID: String) throws -> Self {
        let prefix = "v2-specdec/test-assistant/v1"
        let storeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("catalog-assistant-\(UUID().uuidString)", isDirectory: true)
        let directory = SpecDecStore.artifactDirectory(root: storeRoot, r2Prefix: prefix)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configBytes = Data(#"{"model_type":"gemma4_assistant"}"#.utf8)
        let weightBytes = Data(repeating: 0x5a, count: 4096)
        // Listed in path order: the store aggregates file digests sorted by path.
        let files = [(path: "config.json", bytes: configBytes, role: "config"),
                     (path: "model.safetensors", bytes: weightBytes, role: "weight")]
        var aggregate = SHA256()
        for file in files {
            try file.bytes.write(to: directory.appendingPathComponent(file.path))
            SHA256.hash(data: file.bytes).withUnsafeBytes { aggregate.update(bufferPointer: $0) }
        }
        let manifest = ModelManifest(
            schemaVersion: 1, modelID: "darkbloom/test-assistant", version: "v1", r2Prefix: prefix,
            aggregateSHA256: hex(aggregate.finalize()),
            totalSizeBytes: Int64(configBytes.count + weightBytes.count), fileCount: files.count,
            files: files.map { ManifestFile(path: $0.path, sizeBytes: Int64($0.bytes.count),
                                            sha256: hex(SHA256.hash(data: $0.bytes)), role: $0.role) },
            createdAt: Date(timeIntervalSince1970: 0))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: directory.appendingPathComponent(SpecDecStore.manifestFileName))
        let model = CatalogModel(
            id: modelID, s3Name: "unused", displayName: modelID, sizeGb: 1,
            metadata: ["spec_dec": .object([
                ("r2_prefix", .string(prefix)),
                ("manifest_sha256", .string(hex(SHA256.hash(data: manifestData)))),
                ("total_size_bytes", .int(manifest.totalSizeBytes)),
                ("file_count", .int(Int64(files.count))),
                ("max_file_count", .int(64)),
                ("allowed_file_types", .array([.string("config"), .string("weight")])),
                ("config_sha256", .string(hex(SHA256.hash(data: configBytes)))),
                ("revision", .string(manifest.version)),
            ])])
        let funnel = SpecDecArtifactFunnel(
            resolver: SpecDecResolver(storeRoot: storeRoot, cdnBaseURL: "http://127.0.0.1:9"),
            catalog: PinnedAssistantCatalog(pinned: model))
        return Self(storeRoot: storeRoot, directory: directory, funnel: funnel)
    }

    /// Removes the store. Shutting `funnel` down stays with whoever installed it.
    func remove() {
        try? FileManager.default.removeItem(at: storeRoot)
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

private actor PinnedAssistantCatalog: SpecDecCatalogLooking {
    let pinned: CatalogModel
    init(pinned: CatalogModel) { self.pinned = pinned }
    func cachedModel(id: String) -> CatalogModel? { id == pinned.id ? pinned : nil }
    func model(id: String) async throws -> CatalogModel? { id == pinned.id ? pinned : nil }
}
