import CryptoKit
import DarkbloomClusterProtocol
import DarkbloomClusterRuntime
import XCTest
@testable import DarkbloomClusterWorker

/// The worker's read-once metallib binding, with a recorded install in place
/// of `GPU.setDefaultLibrary`, and its launch digest check: no GPU work.
final class WorkerMetallibBindingTests: XCTestCase {
    private final class Installed: @unchecked Sendable {
        private let lock = NSLock()
        private var libraries: [NSData] = []
        func record(_ library: NSData) { lock.withLock { libraries.append(library) } }
        var all: [NSData] { lock.withLock { libraries } }
    }

    private struct Refused: Error {}

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("worker-metallib-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testBindsTheColocatedBytesOnceAndReportsTheirDigest() throws {
        let executable = root.appendingPathComponent("darkbloom-cluster-worker")
        let library = root.appendingPathComponent("mlx.metallib")
        let original = Data("worker-metallib-bytes".utf8)
        try original.write(to: library)
        let installed = Installed()
        let binding = WorkerMetallibBinding(install: { installed.record($0) })

        XCTAssertNil(binding.sha256)
        let bound = try binding.bind(executableURL: executable)
        XCTAssertEqual(bound, digest(original))
        XCTAssertEqual(binding.sha256, bound)
        XCTAssertEqual(installed.all.map { $0 as Data }, [original])

        // A later change to the file reaches neither MLX's bytes nor the digest.
        try Data("changed-after-bind".utf8).write(to: library)
        XCTAssertEqual(try binding.bind(executableURL: executable), bound)
        XCTAssertEqual(installed.all.count, 1)
        XCTAssertEqual(installed.all.first as Data?, original)
        XCTAssertEqual(binding.sha256, digest(original))
    }

    func testFallsBackToResourcesLikeMLX() throws {
        let resources = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let bytes = Data("resources-metallib".utf8)
        try bytes.write(to: resources.appendingPathComponent("mlx.metallib"))
        let binding = WorkerMetallibBinding(install: { _ in })

        XCTAssertEqual(try binding.bind(executableURL: root.appendingPathComponent("worker")), digest(bytes))
    }

    func testRefusesWithoutALibraryOrWhenMLXRefusesIt() throws {
        let executable = root.appendingPathComponent("darkbloom-cluster-worker")
        let installed = Installed()
        let missing = WorkerMetallibBinding(install: { installed.record($0) })
        XCTAssertThrowsError(try missing.bind(executableURL: executable)) {
            XCTAssertTrue("\($0)".contains("No mlx.metallib"), "\($0)")
        }
        XCTAssertTrue(installed.all.isEmpty)

        try Data().write(to: root.appendingPathComponent("mlx.metallib"))
        XCTAssertThrowsError(try missing.bind(executableURL: executable)) {
            XCTAssertTrue("\($0)".contains("Cannot read"), "\($0)")
        }
        XCTAssertTrue(installed.all.isEmpty)
        XCTAssertNil(missing.sha256)

        try Data("library".utf8).write(to: root.appendingPathComponent("mlx.metallib"))
        let refusing = WorkerMetallibBinding(install: { _ in throw Refused() })
        XCTAssertThrowsError(try refusing.bind(executableURL: executable)) {
            XCTAssertTrue("\($0)".contains("MLX refused"), "\($0)")
        }
        XCTAssertNil(refusing.sha256)
    }

    /// Each launcher digest is compared with what the worker runs before any
    /// GPU work: a match runs, a difference never does, and only a worker
    /// outside the release serving gate may start without one.
    func testLaunchDigestsMustMatchWhatTheWorkerRuns() throws {
        let executable = root.appendingPathComponent("darkbloom-cluster-worker")
        try Data("launch-checked-library".utf8).write(to: root.appendingPathComponent("mlx.metallib"))
        let bound = try WorkerMetallibBinding(install: { _ in }).bind(executableURL: executable)
        let running: [ClusterWorkerLaunchDigest: String] = [
            .metallib: bound, .resourceLibrary: ClusterKernelSources.pagedAttentionSHA256]
        let other = digest(Data("another-library".utf8))
        let names: [ClusterWorkerLaunchDigest: String] = [.metallib: "metallib", .resourceLibrary: "resource-library"]

        for kind in ClusterWorkerLaunchDigest.allCases {
            let value = try XCTUnwrap(running[kind]), name = try XCTUnwrap(names[kind])
            for required in [true, false] {
                XCTAssertEqual(try WorkerLaunchDigestCheck.require(kind, running: value, expected: value, required: required),
                    "darkbloom-\(name)-v1 sha256=\(value) launcher=matched")
                XCTAssertThrowsError(try WorkerLaunchDigestCheck.require(kind, running: value, expected: other, required: required)) {
                    XCTAssertTrue("\($0)".contains("differs from the digest its launcher checked"), "\($0)")
                }
            }
            XCTAssertThrowsError(try WorkerLaunchDigestCheck.require(kind, running: value, expected: nil, required: true)) {
                XCTAssertTrue("\($0)".contains(kind.argument), "\($0)")
            }
            XCTAssertEqual(try WorkerLaunchDigestCheck.require(kind, running: value, expected: nil, required: false),
                "darkbloom-\(name)-v1 sha256=\(value) launcher=none")
        }
    }

    /// The paged-attention source the worker compiles is built into it, and its
    /// digest is that of the `pagedattention.metal` shipped beside the worker
    /// (copied from the same mlx-swift-lm source), which members register.
    func testCompiledInPagedSourceIsTheShippedFile() throws {
        let shipped = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("mlx-swift-lm/Libraries/MLXLMCommon/ContinuousBatchingV2/Paged/pagedattention.metal")
        XCTAssertEqual(ClusterKernelSources.pagedAttentionSHA256, digest(try Data(contentsOf: shipped)))
    }
}
