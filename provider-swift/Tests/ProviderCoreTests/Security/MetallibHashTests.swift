import CryptoKit
import DarkbloomProcessHardening
import Foundation
import MLX
import Testing
@testable import ProviderCore

/// Records what the binder gives MLX, in place of `GPU.setDefaultLibrary`.
private final class InstalledLibraries: @unchecked Sendable {
    private let lock = NSLock()
    private var installed: [NSData] = []
    private let failure: (any Error)?

    init(failure: (any Error)? = nil) {
        self.failure = failure
    }

    func install(_ library: NSData) throws {
        try lock.withLock {
            installed.append(library)
            if let failure { throw failure }
        }
    }

    var libraries: [NSData] { lock.withLock { installed } }
}

private struct RefusedLibrary: Error {}

private func temporaryDirectory(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

@Suite("metallib hash + runtime-loader locator", .serialized)
struct MetallibHashTests {
    @Test("env override cannot replace the colocated runtime metallib")
    func conflictingEnvironmentAndColocatedFiles() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mlx-loader-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let executable = root.appendingPathComponent("darkbloom")
        let colocated = root.appendingPathComponent("mlx.metallib")
        let environmentOnly = root.appendingPathComponent("approved-env.metallib")
        try Data("executable".utf8).write(to: executable)
        try Data("runtime-colocated".utf8).write(to: colocated)
        try Data("different-approved-env".utf8).write(to: environmentOnly)

        MLXMetallibEnvironment.withPath(environmentOnly.path) {
            let exists: (URL) -> Bool = {
                FileManager.default.fileExists(atPath: $0.path)
            }
            #expect(locateRuntimeMetallib(
                executableURL: executable,
                fileExists: exists
            )?.path == colocated.path)
            #expect(runtimeMetallibHash(
                executableURL: executable,
                fileExists: exists
            ) == hashFile(atPath: colocated.path))
            #expect(runtimeMetallibHash(
                executableURL: executable,
                fileExists: exists
            ) != hashFile(atPath: environmentOnly.path))
        }
    }

    @Test("runtime locator mirrors colocated then Resources precedence")
    func runtimeLoaderPrecedence() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mlx-precedence-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("darkbloom")
        let resourceMetallib = resources.appendingPathComponent("mlx.metallib")
        try Data("executable".utf8).write(to: executable)
        try Data("resource".utf8).write(to: resourceMetallib)
        let exists: (URL) -> Bool = {
            FileManager.default.fileExists(atPath: $0.path)
        }

        #expect(locateRuntimeMetallib(
            executableURL: executable,
            fileExists: exists
        )?.path == resourceMetallib.path)

        let colocated = root.appendingPathComponent("mlx.metallib")
        try Data("colocated".utf8).write(to: colocated)
        #expect(locateRuntimeMetallib(
            executableURL: executable,
            fileExists: exists
        )?.path == colocated.path)
    }

    @Test("MLX gets the bytes that were hashed; a later file change does not reach them")
    func boundBytesSurviveFileChange() throws {
        let root = try temporaryDirectory("mlx-bytes")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("mlx.metallib")
        let approved = Data("approved-runtime-bytes".utf8)
        try approved.write(to: source)
        let recorder = InstalledLibraries()
        let binder = RuntimeMetallibBinder(locateDefault: { nil }, install: { try recorder.install($0) })

        let digest = try #require(binder.bind(from: source))
        let installed = try #require(recorder.libraries.first)
        #expect(recorder.libraries.count == 1)
        #expect(installed as Data == approved)
        #expect(digest == sha256(installed as Data))

        try Data("changed-after-bind".utf8).write(to: source)
        #expect(hashFile(atPath: source.path) != digest)
        #expect(installed as Data == approved)
        #expect(sha256(installed as Data) == digest)
        #expect(binder.bindingInfo()?.digest == digest)
    }

    @Test("explicit URL binds without the default locator; a rebind installs nothing")
    func explicitURLBinding() throws {
        let root = try temporaryDirectory("explicit-bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        let macOSDirectory = root
            .appendingPathComponent("ProviderCorePackageTests.xctest/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDirectory, withIntermediateDirectories: true)
        let explicitURL = macOSDirectory.appendingPathComponent("mlx.metallib")
        try Data("explicit-test-bundle-metallib".utf8).write(to: explicitURL)
        let recorder = InstalledLibraries()
        let binder = RuntimeMetallibBinder(
            locateDefault: {
                Issue.record("an explicit URL must not consult the default locator")
                return nil
            },
            install: { try recorder.install($0) }
        )

        let digest = try #require(binder.bind(from: explicitURL))
        #expect(digest == hashFile(atPath: explicitURL.path))
        #expect(binder.bindingInfo() == RuntimeMetallibBindingInfo(
            sourceURL: explicitURL.standardizedFileURL.resolvingSymlinksInPath(),
            digest: digest
        ))

        #expect(binder.bind(from: explicitURL) == digest)
        #expect(recorder.libraries.count == 1)
    }

    @Test("nil bind resolves the production locator")
    func nilBindingUsesProductionLocator() throws {
        let root = try temporaryDirectory("default-bind")
        defer { try? FileManager.default.removeItem(at: root) }
        let productionURL = root.appendingPathComponent("mlx.metallib")
        try Data("production-colocated-metallib".utf8).write(to: productionURL)
        let recorder = InstalledLibraries()
        let binder = RuntimeMetallibBinder(locateDefault: { productionURL }, install: { try recorder.install($0) })

        let digest = try #require(binder.bind(from: nil))
        #expect(digest == hashFile(atPath: productionURL.path))
        #expect(sha256(try #require(recorder.libraries.first) as Data) == digest)
    }

    @Test("bound source rejects a different path or changed bytes")
    func conflictingBindingFailsClosed() throws {
        let root = try temporaryDirectory("conflicting-bind")
        defer { try? FileManager.default.removeItem(at: root) }
        let firstURL = root.appendingPathComponent("first.metallib")
        let secondURL = root.appendingPathComponent("second.metallib")
        let first = Data("first-approved-bytes".utf8)
        try first.write(to: firstURL)
        try Data("second-approved-bytes".utf8).write(to: secondURL)
        let recorder = InstalledLibraries()
        let binder = RuntimeMetallibBinder(locateDefault: { nil }, install: { try recorder.install($0) })

        let firstDigest = try #require(binder.bind(from: firstURL))
        #expect(binder.bind(from: secondURL) == nil)

        try Data("mutated-after-bind".utf8).write(to: firstURL)
        #expect(binder.bind(from: firstURL) == nil)
        #expect(recorder.libraries.count == 1)
        #expect(recorder.libraries.first as Data? == first)
        #expect(binder.bindingInfo()?.digest == firstDigest)
    }

    @Test("a refused install or an unreadable source binds nothing")
    func failedBindingLeavesNothingBound() throws {
        let root = try temporaryDirectory("refused-bind")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("mlx.metallib")
        try Data("library".utf8).write(to: source)

        let refusing = InstalledLibraries(failure: RefusedLibrary())
        let refused = RuntimeMetallibBinder(locateDefault: { nil }, install: { try refusing.install($0) })
        #expect(refused.bind(from: source) == nil)
        #expect(refused.bindingInfo() == nil)
        #expect(refusing.libraries.count == 1)

        let recorder = InstalledLibraries()
        let binder = RuntimeMetallibBinder(locateDefault: { nil }, install: { try recorder.install($0) })
        let empty = root.appendingPathComponent("empty.metallib")
        try Data().write(to: empty)
        for unusable in [root.appendingPathComponent("missing.metallib"), empty, root] {
            #expect(binder.bind(from: unusable) == nil)
        }
        #expect(binder.bind(from: nil) == nil)
        #expect(recorder.libraries.isEmpty)
        #expect(binder.bindingInfo() == nil)
    }

    @Test("after the first GPU operation MLX refuses the bytes and nothing is bound")
    func lateBindingFailsClosed() throws {
        // The first GPU operation makes MLX create its default library.
        let sum = MLXArray([1, 2, 3] as [Float]) + MLXArray([4, 5, 6] as [Float])
        eval(sum)
        #expect(sum.asArray(Float.self) == [5, 7, 9])
        let root = try temporaryDirectory("late-bind")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("mlx.metallib")
        try Data(repeating: 0x5a, count: 4096).write(to: source)
        let binder = RuntimeMetallibBinder(locateDefault: { nil }, install: { try GPU.setDefaultLibrary($0) })

        #expect(binder.bind(from: source) == nil)
        #expect(binder.bindingInfo() == nil)
        #expect((MLXArray([2] as [Float]) * 3).asArray(Float.self) == [6])
    }

    @Test("runtime locator fails closed when loader-visible files are absent")
    func runtimeLocatorAbsent() {
        let executable = URL(fileURLWithPath: "/no/such/provider/darkbloom")
        #expect(locateRuntimeMetallib(
            executableURL: executable,
            fileExists: { _ in false }
        ) == nil)
        #expect(runtimeMetallibHash(
            executableURL: executable,
            fileExists: { _ in false }
        ) == nil)
    }
}
