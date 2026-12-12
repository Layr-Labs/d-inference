import DarkbloomProcessHardening
import Darwin
import Foundation
import Metal
import MLX

enum WorkerSealedMetalPipelines {
    typealias Manifest = SealedMetalArtifacts.Manifest

    private static let archiveMagic = Data("DBMTLAR1".utf8)
    private static let subsystem = "dev.darkbloom.cluster-worker"
    // The worker initializes once, before it starts native work.
    nonisolated(unsafe) private static var retained: [Snapshot] = []

    final class Snapshot {
        let descriptor: Int32
        var path: String { "/dev/fd/\(descriptor)" }

        init(descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }
    }

    static func manifestDirectory(executableURL: URL?) -> URL? {
        guard let helperDirectory = executableURL?.resolvingSymlinksInPath().deletingLastPathComponent(),
              helperDirectory.lastPathComponent == "Helpers" else { return nil }
        let contents = helperDirectory.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension == "app" else { return nil }
        return contents.appendingPathComponent("Resources/darkbloom-mlx-sealed", isDirectory: true)
    }

    static func decide(
        manifest: Manifest, architecture: String?, macosMajor: Int,
        boundMetallibSHA256: String, modelID: String
    ) -> SealedMetalArtifacts.CoverageDecision {
        SealedMetalArtifacts.releaseCoverage(
            manifest: manifest, architecture: architecture, macosMajor: macosMajor,
            metallibSHA256: boundMetallibSHA256, candidateModels: [modelID])
    }

    static func prepare(modelID: String) throws {
        // Standalone developer workers have no release pin or bundled policy.
        try SealedMetalArtifacts.publishPagedAttentionPath(nil)
        guard !pinnedManifestSHA256.isEmpty else { return }
        guard let directory = manifestDirectory(executableURL: Bundle.main.executableURL) else {
            throw SealedMetalArtifacts.Failure.file(SealedMetalArtifacts.manifestName)
        }
        let manifest = try SealedMetalArtifacts.loadPinnedManifest(directory: directory, pin: pinnedManifestSHA256)
        let helpers = directory.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers", isDirectory: true)
        _ = try SealedMetalArtifacts.verifiedBytes(
            at: helpers.appendingPathComponent("mlx.metallib"), digest: manifest.mlxMetallibSha256)
        let decision = decide(
            manifest: manifest, architecture: MTLCreateSystemDefaultDevice()?.architecture.name,
            macosMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            boundMetallibSHA256: manifest.mlxMetallibSha256, modelID: modelID)
        let staged = try stage(manifest: manifest, archive: decision.archive, directory: directory)
        if decision.mode == .enforce {
            try GPU.setSealedPipelines(.enforce, archives: staged.archive.map { [$0.path] } ?? [],
                                       kernelPack: decision.archive == nil ? nil : staged.pack.path)
        }
        try SealedMetalArtifacts.publishPagedAttentionPath(staged.pagedAttention?.path)
        let retainedSnapshots = (decision.mode == .enforce ? [staged.archive, staged.pack] : [])
            + [staged.pagedAttention]
        retained = retainedSnapshots.compactMap { $0 }
        FileHandle.standardError.write(
            Data("sealed Metal pipelines: \(decision.mode.rawValue) (\(decision.reason))\n".utf8))
    }

    static func stage(
        manifest: Manifest, archive: Manifest.Archive?, directory: URL, stagingDirectory: URL? = nil
    ) throws -> (archive: Snapshot?, pack: Snapshot, pagedAttention: Snapshot?) {
        let source = directory.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/pagedattention.metal")
        return try SealedMetalArtifacts.stageLibraries(
            manifest: manifest, archive: archive, directory: directory, pagedSource: source, magic: archiveMagic
        ) { file, digest, magic in
            try makeSealedSnapshot(sourceURL: SealedMetalArtifacts.artifactURL(in: directory, file: file),
                                   expectedSHA256: digest, magic: magic, stagingDirectory: stagingDirectory)
        }
    }

    static func makeSealedSnapshot(
        sourceURL: URL, expectedSHA256: String, magic: Data?, stagingDirectory: URL? = nil,
        beforeReadbackVerification: ((Int32) -> Void)? = nil
    ) throws -> Snapshot {
        Snapshot(descriptor: try SealedMetalArtifacts.makeSnapshotDescriptor(
            sourceURL: sourceURL, expectedSHA256: expectedSHA256, magic: magic, subsystem: subsystem,
            stagingDirectory: stagingDirectory, beforeReadbackVerification: beforeReadbackVerification))
    }
}
