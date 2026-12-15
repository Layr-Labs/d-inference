import CryptoKit
import DarkbloomClusterProtocol
import Foundation
import Testing
@testable import ProviderCore

/// The library digest an installed owner passes to its worker: the library
/// beside a worker that compares one, and, when a member started the owner,
/// the digest that member checked, which must be the same.
@Suite struct DistributedInstalledWorkerMetallibTests {
    private func folder() throws -> URL {
        // The installed-file reader opens every component without following
        // links: use the real path (/var is a link).
        guard let real = realpath(NSTemporaryDirectory(), nil) else { throw POSIXError(.ENOENT) }
        defer { free(real) }
        let url = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("worker-metallib-\(UUID().uuidString)")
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

    @Test func aWorkerThatComparesTheDigestIsDetectedFromItsBytes() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let current = root.appendingPathComponent("current"), older = root.appendingPathComponent("older")
        try write(Data("worker \(ClusterWorkerMetallibDigest.argument) bytes".utf8), to: current, mode: 0o755)
        try write(Data("worker without the argument".utf8), to: older, mode: 0o755)
        #expect(try DistributedInstalledWorkerFeatures.inspect(identity(current), deadline: deadline).acceptsMetallibDigest)
        #expect(try !DistributedInstalledWorkerFeatures.inspect(identity(older), deadline: deadline).acceptsMetallibDigest)
    }

    @Test func theLibraryIsTheOneTheWorkerReads() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let worker = root.appendingPathComponent("darkbloom-cluster-worker")
        try write(Data("worker".utf8), to: worker, mode: 0o755)
        let executable = try identity(worker)
        #expect(throws: ClusterConfigurationError.self) {
            _ = try DistributedInstalledValidation.workerMetallib(beside: executable, deadline: deadline)
        }

        // Like the worker's own lookup: `Resources/` when nothing is beside it, the colocated library first.
        let resources = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fallback = Data("resources library".utf8), colocated = Data("colocated library".utf8)
        try write(fallback, to: resources.appendingPathComponent("mlx.metallib"))
        #expect(try DistributedInstalledValidation.workerMetallib(beside: executable, deadline: deadline).sha256 == hex(fallback))
        try write(colocated, to: root.appendingPathComponent("mlx.metallib"))
        let found = try DistributedInstalledValidation.workerMetallib(beside: executable, deadline: deadline)
        #expect(found.sha256 == hex(colocated) && found.url.lastPathComponent == "mlx.metallib"
            && found.url.deletingLastPathComponent().lastPathComponent == root.lastPathComponent)
    }

    @Test func theMembersDigestMustBeTheVerifiedOne() throws {
        let verified = String(repeating: "0123456789abcdef", count: 4)
        let other = String(repeating: "fedcba9876543210", count: 4)
        let name = ClusterWorkerMetallibDigest.environmentName
        func digest(_ verified: String?, _ environment: [String: String]) throws -> String? {
            try DistributedInstalledValidation.workerMetallibDigest(verified: verified, ownerEnvironment: environment)
        }
        // No member: the owner passes the library it verified, or nothing to a worker that cannot compare one.
        #expect(try digest(verified, [:]) == verified)
        #expect(try digest(nil, [:]) == nil)
        // A member's digest is passed only when it is the verified library's.
        #expect(try digest(verified, [name: verified]) == verified)
        for refused in [(verified, other), (verified, verified.uppercased()), (verified, ""), (nil, verified)] {
            #expect(throws: ClusterConfigurationError.self) { _ = try digest(refused.0, [name: refused.1]) }
        }
    }
}
