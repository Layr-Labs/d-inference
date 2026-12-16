import CryptoKit
import DarkbloomClusterProtocol
import Foundation
import Testing
@testable import ProviderCore

/// The launch digests an installed owner passes to its worker: those of the
/// files beside a worker that compares them, and, when a member started the
/// owner, the digests that member checked, which must be the same. A provider
/// signed by this project's team launches only a worker that compares them all.
@Suite struct DistributedInstalledWorkerLaunchDigestTests {
    private func folder() throws -> URL {
        // The installed-file reader opens every component without following
        // links: use the real path (/var is a link).
        guard let real = realpath(NSTemporaryDirectory(), nil) else { throw POSIXError(.ENOENT) }
        defer { free(real) }
        let url = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("worker-launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func write(_ bytes: Data, to url: URL, mode: Int = 0o644) throws {
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func identity(_ url: URL) throws -> DistributedInstalledFiles.Identity {
        try DistributedInstalledFiles.digest(url, maximumBytes: 1 << 20,
            deadline: DispatchTime.now().uptimeNanoseconds + 5_000_000_000).identity
    }

    private func hex(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

    @Test func theDigestsAWorkerComparesAreDetectedFromItsBytes() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let current = root.appendingPathComponent("current"), partial = root.appendingPathComponent("partial")
        let older = root.appendingPathComponent("older")
        try write(Data("worker --metallib-sha256 and --resource-library-sha256 bytes".utf8), to: current, mode: 0o755)
        try write(Data("worker --metallib-sha256 bytes".utf8), to: partial, mode: 0o755)
        try write(Data("worker without the arguments".utf8), to: older, mode: 0o755)
        let all = Set(ClusterWorkerLaunchDigest.allCases)
        let features = try [current, partial, older].map {
            try DistributedInstalledWorkerFeatures.inspect(identity($0), deadline: deadline)
        }
        #expect(features.map(\.acceptedLaunchDigests) == [all, [.metallib], []])
        // A provider signed by this project's team refuses all but the first; a local build launches any of them.
        try features[0].requireLaunchDigests(required: true)
        for older in features.dropFirst() {
            #expect(throws: ClusterConfigurationError.self) { try older.requireLaunchDigests(required: true) }
            try older.requireLaunchDigests(required: false)
        }
    }

    @Test func theLibraryIsTheOneTheWorkerReads() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let worker = root.appendingPathComponent("darkbloom-cluster-worker")
        try write(Data("worker".utf8), to: worker, mode: 0o755)
        let executable = try identity(worker)
        func library() throws -> DistributedInstalledFiles.Identity {
            try DistributedInstalledValidation.workerLaunchInput(.metallib, beside: executable, deadline: deadline)
        }
        #expect(throws: ClusterConfigurationError.self) { _ = try library() }

        // Like the worker's own lookup: `Resources/` when nothing is beside it, the colocated library first.
        let resources = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fallback = Data("resources library".utf8), colocated = Data("colocated library".utf8)
        try write(fallback, to: resources.appendingPathComponent("mlx.metallib"))
        #expect(try library().sha256 == hex(fallback))
        try write(colocated, to: root.appendingPathComponent("mlx.metallib"))
        let found = try library()
        #expect(found.sha256 == hex(colocated) && found.url.lastPathComponent == "mlx.metallib"
            && found.url.deletingLastPathComponent().lastPathComponent == root.lastPathComponent)
    }

    @Test func thePagedSourceIsTheCopyBesideTheWorker() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let worker = root.appendingPathComponent("darkbloom-cluster-worker")
        try write(Data("worker".utf8), to: worker, mode: 0o755)
        let executable = try identity(worker)
        func source() throws -> DistributedInstalledFiles.Identity {
            try DistributedInstalledValidation.workerLaunchInput(.resourceLibrary, beside: executable, deadline: deadline)
        }
        #expect(throws: ClusterConfigurationError.self) { _ = try source() }
        let shipped = Data("namespace cbv2 {}\n".utf8)
        try write(shipped, to: root.appendingPathComponent("pagedattention.metal"))
        #expect(try source().sha256 == hex(shipped))
    }

    @Test func theMembersDigestsMustBeTheVerifiedOnes() throws {
        let verified = String(repeating: "0123456789abcdef", count: 4)
        let other = String(repeating: "fedcba9876543210", count: 4)
        func digests(_ verified: [ClusterWorkerLaunchDigest: String], _ environment: [String: String]) throws
            -> [ClusterWorkerLaunchDigest: String] {
            try DistributedInstalledValidation.workerLaunchDigests(verified: verified, ownerEnvironment: environment)
        }
        // No member: the owner passes the files it verified, or nothing to a worker that compares none.
        let both: [ClusterWorkerLaunchDigest: String] = [.metallib: verified, .resourceLibrary: other]
        #expect(try digests(both, [:]) == both)
        #expect(try digests([:], [:]) == [:])
        for kind in ClusterWorkerLaunchDigest.allCases {
            let name = kind.environmentName, value = both[kind]!
            // A member's digest is passed only when it is the verified file's.
            #expect(try digests(both, [name: value]) == both)
            var missing = both
            missing[kind] = nil
            for refused in [(both, other == value ? verified : other), (both, value.uppercased()), (both, ""), (missing, value)] {
                #expect(throws: ClusterConfigurationError.self) { _ = try digests(refused.0, [name: refused.1]) }
            }
        }
    }
}
