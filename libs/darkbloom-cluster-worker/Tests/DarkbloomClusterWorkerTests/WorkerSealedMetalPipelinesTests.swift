import CryptoKit
import DarkbloomProcessHardening
import Darwin
import Foundation
import Testing

@testable import DarkbloomClusterWorker

struct WorkerSealedMetalPipelinesTests {
    private func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func withDirectory(_ run: (URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("worker-sealed-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try run(root)
    }

    @Test func findsSealedResourcesBesideBundledHelpers() throws {
        try withDirectory { root in
            let contents = root.appendingPathComponent("Darkbloom.app/Contents")
            let helpers = contents.appendingPathComponent("Helpers")
            try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
            let worker = helpers.appendingPathComponent("darkbloom-cluster-worker")
            try Data().write(to: worker)
            let link = root.appendingPathComponent("launcher-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: worker)
            let directory = contents.resolvingSymlinksInPath()
                .appendingPathComponent("Resources/darkbloom-mlx-sealed")
            #expect(WorkerSealedMetalPipelines.manifestDirectory(executableURL: worker)?.path == directory.path)
            #expect(WorkerSealedMetalPipelines.manifestDirectory(executableURL: link)?.path == directory.path)
            #expect(WorkerSealedMetalPipelines.manifestDirectory(executableURL: root.appendingPathComponent("worker")) == nil)
            #expect(WorkerSealedMetalPipelines.manifestDirectory(executableURL: nil) == nil)
            #expect(WorkerSealedMetalPipelines.pinnedManifestSHA256.isEmpty)
        }
    }

    @Test func matchesWorkerModelAndRequiresReplayOnNAX() throws {
        let manifest = try WorkerSealedMetalPipelines.Manifest.decode(Data("""
            {
              "schema":"darkbloom-sealed-pipelines/1", "mlx_metallib_sha256":"base",
              "kernel_pack":{"file":"pack","sha256":"pack_digest"}, "uncovered":"report",
              "archives":[
                {"architecture":"applegpu_g17s","macos_major":27,"file":"nax","sha256":"archive"},
                {"architecture":"applegpu_g17p","macos_major":27,"file":"non-nax","sha256":"archive"}
              ],
              "enforce":[
                {"architecture":"applegpu_g17s","macos_major":27,"models":["qualified"],"nax_binary_archive_replay":true},
                {"architecture":"applegpu_g17s","macos_major":27,"models":["unqualified"]},
                {"architecture":"applegpu_g17p","macos_major":27,"models":["non-nax"]}
              ]
            }
            """.utf8))
        func decide(_ model: String, architecture: String = "applegpu_g17s") -> String {
            WorkerSealedMetalPipelines.decide(
                manifest: manifest, architecture: architecture, macosMajor: 27,
                boundMetallibSHA256: "base", modelID: model).mode.rawValue
        }
        #expect(decide("qualified") == "enforce")
        #expect(decide("unqualified") == "report")
        #expect(decide("uncovered") == "report")
        #expect(decide("non-nax", architecture: "applegpu_g17p") == "enforce")
    }

    @Test func privateSnapshotChecksReadbackBeforeReturning() throws {
        try withDirectory { root in
            let staging = root.appendingPathComponent("stage")
            let source = root.appendingPathComponent("pack")
            let bytes = Data("sealed file".utf8)
            try bytes.write(to: source)
            func snapshot(_ hook: ((Int32) -> Void)? = nil) throws -> WorkerSealedMetalPipelines.Snapshot {
                try WorkerSealedMetalPipelines.makeSealedSnapshot(
                    sourceURL: source, expectedSHA256: digest(bytes), magic: nil, stagingDirectory: staging,
                    beforeReadbackVerification: hook)
            }
            let verified = try snapshot { fd in
                var info = stat()
                #expect(fstat(fd, &info) == 0)
                #expect(info.st_nlink == 0)
            }
            #expect(try Data(contentsOf: URL(fileURLWithPath: verified.path)) == bytes)
            var info = stat()
            #expect(lstat(staging.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o700)
            #expect(info.st_uid == geteuid())
            #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
            #expect(throws: SealedMetalArtifacts.Failure.digest(file: "pack")) {
                try snapshot { fd in
                    var byte: UInt8 = 0
                    #expect(pwrite(fd, &byte, 1, 0) == 1)
                }
            }
            try #require(chmod(staging.path, 0o755) == 0)
            #expect(throws: SealedMetalArtifacts.Failure.file(staging.path)) { try snapshot() }
        }
    }

    @Test func verifiesBundledPagedAttentionSourceAndLibrary() throws {
        try withDirectory { root in
            let contents = root.appendingPathComponent("Darkbloom.app/Contents")
            let helpers = contents.appendingPathComponent("Helpers")
            let sealed = contents.appendingPathComponent("Resources/darkbloom-mlx-sealed")
            for path in [helpers, sealed] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            }
            let source = helpers.appendingPathComponent("pagedattention.metal")
            let library = sealed.appendingPathComponent("pagedattention.sealedmetallib")
            let sourceData = Data("Metal source".utf8)
            let payload = Data("MTLB Metal library".utf8)
            let wrapped = Data("DBMTLAR1".utf8) + payload
            let pack = Data("pack".utf8)
            try sourceData.write(to: source)
            try wrapped.write(to: library)
            try pack.write(to: sealed.appendingPathComponent("pack"))
            let manifest = try WorkerSealedMetalPipelines.Manifest.decode(Data("""
                {
                  "schema":"darkbloom-sealed-pipelines/1", "mlx_metallib_sha256":"base",
                  "kernel_pack":{"file":"pack","sha256":"\(digest(pack))"},
                  "archives":[], "enforce":[], "uncovered":"report",
                  "paged_attention":{"file":"pagedattention.sealedmetallib","sha256":"\(digest(wrapped))",
                                     "source_sha256":"\(digest(sourceData))"}
                }
                """.utf8))
            func stage() throws -> WorkerSealedMetalPipelines.Snapshot {
                try #require(WorkerSealedMetalPipelines.stage(
                    manifest: manifest, archive: nil, directory: sealed,
                    stagingDirectory: root.appendingPathComponent("stage")).pagedAttention)
            }
            let verified = try stage()
            #expect(try Data(contentsOf: URL(fileURLWithPath: verified.path)) == payload)
            try Data("altered".utf8).write(to: source)
            #expect(throws: SealedMetalArtifacts.Failure.digest(file: "pagedattention.metal")) { try stage() }
        }
    }
}
