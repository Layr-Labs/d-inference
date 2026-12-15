import CryptoKit
import XCTest
@testable import DarkbloomClusterWorker

/// The worker's read-once metallib binding, with a recorded install in place
/// of `GPU.setDefaultLibrary`: no GPU work.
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

    /// The launcher's digest is compared with the bound bytes' before any GPU
    /// work: a match runs, a difference never does, and only a worker outside
    /// the release serving gate may start without one.
    func testLaunchDigestMustMatchTheBoundBytes() throws {
        let executable = root.appendingPathComponent("darkbloom-cluster-worker")
        let bytes = Data("launch-checked-library".utf8)
        try bytes.write(to: root.appendingPathComponent("mlx.metallib"))
        let bound = try WorkerMetallibBinding(install: { _ in }).bind(executableURL: executable)
        let other = digest(Data("another-library".utf8))

        for required in [true, false] {
            XCTAssertEqual(try WorkerMetallibBinding.requireLaunchDigest(bound: bound, expected: bound, required: required),
                "darkbloom-metallib-v1 sha256=\(bound) launcher=matched")
            XCTAssertThrowsError(try WorkerMetallibBinding.requireLaunchDigest(bound: bound, expected: other, required: required)) {
                XCTAssertTrue("\($0)".contains("differ from the digest its launcher checked"), "\($0)")
            }
        }
        XCTAssertThrowsError(try WorkerMetallibBinding.requireLaunchDigest(bound: bound, expected: nil, required: true)) {
            XCTAssertTrue("\($0)".contains("--metallib-sha256"), "\($0)")
        }
        XCTAssertEqual(try WorkerMetallibBinding.requireLaunchDigest(bound: bound, expected: nil, required: false),
            "darkbloom-metallib-v1 sha256=\(bound) launcher=none")
    }
}
