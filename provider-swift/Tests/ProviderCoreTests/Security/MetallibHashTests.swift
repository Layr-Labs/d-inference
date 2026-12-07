import Foundation
import Testing
@testable import ProviderCore

private final class MetallibBinderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [String] = []
    private var recordedLoaderPaths: [String] = []

    func event(_ value: String) {
        lock.lock()
        recordedEvents.append(value)
        lock.unlock()
    }

    func loaderPath(_ value: String) {
        lock.lock()
        recordedLoaderPaths.append(value)
        lock.unlock()
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }

    var loaderPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedLoaderPaths
    }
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

    @Test("anonymous runtime snapshot survives post-registration path swap")
    func boundSnapshotSurvivesSourceSwap() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mlx-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("mlx.metallib")
        try Data("approved-runtime-bytes".utf8).write(to: source)
        var namedWriterOpened = false
        let snapshot = try makeRuntimeMetallibSnapshot(
            sourceURL: source,
            onAnonymousReady: { temporaryPath in
                namedWriterOpened =
                    FileHandle(forWritingAtPath: temporaryPath) != nil
            }
        )
        #expect(!namedWriterOpened)
        let approvedDigest = snapshot.digest
        try Data("swapped-after-registration".utf8).write(to: source)

        #expect(hashFile(atPath: source.path) != approvedDigest)
        #expect(hashFile(atPath: snapshot.loaderPath) == approvedDigest)
    }

    @Test("explicit test-bundle URL binds and hashes the anonymous snapshot")
    func explicitTestBundleURLBinding() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("explicit-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let macOSDirectory = root
            .appendingPathComponent("ProviderCorePackageTests.xctest", isDirectory: true)
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(
            at: macOSDirectory, withIntermediateDirectories: true)
        let explicitURL = macOSDirectory.appendingPathComponent("mlx.metallib")
        try Data("explicit-test-bundle-metallib".utf8).write(to: explicitURL)
        let recorder = MetallibBinderRecorder()
        let binder = RuntimeMetallibBinder(
            locateDefault: {
                recorder.event("default-locator")
                return nil
            },
            setLoaderPath: { recorder.loaderPath($0) }
        )

        let digest = try #require(binder.bind(from: explicitURL))
        let loaderPath = try #require(recorder.loaderPaths.first)
        #expect(recorder.events.isEmpty)
        #expect(recorder.loaderPaths.count == 1)
        #expect(digest == hashFile(atPath: explicitURL.path))
        #expect(hashFile(atPath: loaderPath) == digest)
        #expect(binder.bindingInfo() == RuntimeMetallibBindingInfo(
            sourceURL: explicitURL.standardizedFileURL.resolvingSymlinksInPath(),
            loaderPath: loaderPath,
            digest: digest
        ))

        #expect(binder.bind(from: explicitURL) == digest)
        #expect(recorder.loaderPaths.count == 1)
    }

    @Test("nil bind resolves the production locator")
    func nilBindingUsesProductionLocator() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("default-bind-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let productionURL = root.appendingPathComponent("mlx.metallib")
        try Data("production-colocated-metallib".utf8).write(to: productionURL)
        let recorder = MetallibBinderRecorder()
        let binder = RuntimeMetallibBinder(
            locateDefault: {
                recorder.event("default-locator")
                return productionURL
            },
            setLoaderPath: { recorder.loaderPath($0) }
        )

        let digest = try #require(binder.bind(from: nil))
        #expect(recorder.events == ["default-locator"])
        #expect(digest == hashFile(atPath: productionURL.path))
        #expect(hashFile(atPath: try #require(recorder.loaderPaths.first)) == digest)
    }

    @Test("bound source rejects a different path or changed digest")
    func conflictingBindingFailsClosed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("conflicting-bind-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let firstURL = root.appendingPathComponent("first.metallib")
        let secondURL = root.appendingPathComponent("second.metallib")
        try Data("first-approved-bytes".utf8).write(to: firstURL)
        try Data("second-approved-bytes".utf8).write(to: secondURL)
        let recorder = MetallibBinderRecorder()
        let binder = RuntimeMetallibBinder(
            locateDefault: { nil },
            setLoaderPath: { recorder.loaderPath($0) }
        )

        let firstDigest = try #require(binder.bind(from: firstURL))
        let retainedLoaderPath = try #require(recorder.loaderPaths.first)
        #expect(binder.bind(from: secondURL) == nil)

        try Data("mutated-after-bind".utf8).write(to: firstURL)
        #expect(binder.bind(from: firstURL) == nil)
        #expect(recorder.loaderPaths.count == 1)
        #expect(binder.bindingInfo()?.digest == firstDigest)
        #expect(hashFile(atPath: retainedLoaderPath) == firstDigest)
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

/// Debug builds' snapshot directory (`privateDirectory: false`).
@Suite("runtime metallib temporary directory", .serialized)
struct RuntimeMetallibTemporaryDirectoryTests {
    @Test("explicit TMPDIR is used and the snapshot is anonymous before copying")
    func explicitDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("metallib temp \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.metallib")
        try Data("approved source".utf8).write(to: source)
        for directory in [root.path, root.path + "/"] {
            var selectedPath: String?
            let snapshot = try makeRuntimeMetallibSnapshot(
                sourceURL: source, environment: ["TMPDIR": directory], privateDirectory: false,
                onAnonymousReady: { path in
                    selectedPath = path
                    #expect(!FileManager.default.fileExists(atPath: path))
                    #expect(FileHandle(forWritingAtPath: path) == nil)
                })
            let selected = try #require(selectedPath)
            #expect(URL(fileURLWithPath: selected).deletingLastPathComponent().path == root.path)
            #expect(hashFile(atPath: snapshot.loaderPath) == snapshot.digest)
            #expect(snapshot.digest == hashFile(atPath: source.path))
        }
    }

    @Test("invalid or missing explicit TMPDIR fails without fallback")
    func invalidDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("metallib-invalid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.metallib")
        try Data("source".utf8).write(to: source)
        for directory in ["", "relative", "/invalid\0suffix"] {
            #expect(throws: RuntimeMetallibBindingError.invalidTemporaryDirectory) {
                try makeRuntimeMetallibSnapshot(sourceURL: source, environment: ["TMPDIR": directory],
                                                privateDirectory: false)
            }
        }
        #expect(throws: RuntimeMetallibBindingError.snapshotCreateFailed) {
            try makeRuntimeMetallibSnapshot(
                sourceURL: source, environment: ["TMPDIR": root.appendingPathComponent("missing").path],
                privateDirectory: false)
        }
        #expect(throws: RuntimeMetallibBindingError.snapshotCreateFailed) {
            try makeRuntimeMetallibSnapshot(sourceURL: source, environment: ["TMPDIR": source.path],
                                            privateDirectory: false)
        }
    }

    @Test("absent TMPDIR preserves Foundation's default")
    func defaultDirectory() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("metallib-default-\(UUID().uuidString)")
        try Data("source".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        var selectedPath: String?
        _ = try makeRuntimeMetallibSnapshot(sourceURL: source, environment: [:], privateDirectory: false,
                                            onAnonymousReady: { selectedPath = $0 })
        let selected = try #require(selectedPath)
        #expect(URL(fileURLWithPath: selected).deletingLastPathComponent().path == URL(fileURLWithPath: NSTemporaryDirectory()).path)
    }
}

/// Release builds keep the snapshot out of any directory the launch
/// environment names (`makeRuntimeMetallibSnapshot(privateDirectory: true)`).
@Suite("runtime metallib private snapshot directory", .serialized)
struct RuntimeMetallibPrivateDirectoryTests {
    private static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("metallib-private-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func permissions(_ path: String) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber).intValue
    }

    @Test("TMPDIR is ignored; the snapshot is anonymous in an owner-only directory")
    func ignoresTMPDIR() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = root.appendingPathComponent("environment-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let userTemporary = root.appendingPathComponent("user-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: userTemporary, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.metallib")
        try Data("approved runtime bytes".utf8).write(to: source)

        var selectedPath: String?
        let snapshot = try makeRuntimeMetallibSnapshot(
            sourceURL: source, environment: ["TMPDIR": elsewhere.path],
            privateDirectory: true, userTemporaryDirectory: { userTemporary.path },
            onAnonymousReady: { path in
                selectedPath = path
                #expect(!FileManager.default.fileExists(atPath: path))
                #expect(FileHandle(forWritingAtPath: path) == nil)
            })
        let selected = try #require(selectedPath)
        let directory = userTemporary.appendingPathComponent(privateMetallibSnapshotDirectoryName)
        #expect(URL(fileURLWithPath: selected).deletingLastPathComponent().path == directory.path)
        #expect(try Self.permissions(directory.path) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        #expect(snapshot.digest == hashFile(atPath: source.path))
        #expect(hashFile(atPath: snapshot.loaderPath) == snapshot.digest)
    }

    @Test("an existing directory of this user's is narrowed to 0700 and reused")
    func narrowsExistingDirectory() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(privateMetallibSnapshotDirectoryName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let source = root.appendingPathComponent("source.metallib")
        try Data("source".utf8).write(to: source)
        let snapshot = try makeRuntimeMetallibSnapshot(
            sourceURL: source, environment: [:], privateDirectory: true, userTemporaryDirectory: { root.path })
        #expect(try Self.permissions(directory.path) == 0o700)
        #expect(hashFile(atPath: snapshot.loaderPath) == snapshot.digest)
    }

    @Test("a symbolic link in place of the directory is refused, not followed")
    func refusesSymbolicLinkDirectory() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(privateMetallibSnapshotDirectoryName), withDestinationURL: target)
        let source = root.appendingPathComponent("source.metallib")
        try Data("source".utf8).write(to: source)
        #expect(throws: RuntimeMetallibBindingError.invalidTemporaryDirectory) {
            try makeRuntimeMetallibSnapshot(
                sourceURL: source, environment: [:], privateDirectory: true, userTemporaryDirectory: { root.path })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    @Test("an unset, relative or missing user temporary directory fails without fallback")
    func invalidUserTemporaryDirectory() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.metallib")
        try Data("source".utf8).write(to: source)
        for directory in [nil, "", "relative", root.appendingPathComponent("missing").path] as [String?] {
            #expect(throws: RuntimeMetallibBindingError.invalidTemporaryDirectory) {
                try makeRuntimeMetallibSnapshot(
                    sourceURL: source, environment: ["TMPDIR": root.path], privateDirectory: true,
                    userTemporaryDirectory: { directory })
            }
        }
    }

    @Test("the system's per-user temporary directory is an existing directory of this user's")
    func systemUserTemporaryDirectory() throws {
        let directory = try #require(darwinUserTemporaryDirectory())
        #expect(directory.hasPrefix("/"))
        let attributes = try FileManager.default.attributesOfItem(atPath: directory)
        #expect(attributes[.type] as? FileAttributeType == .typeDirectory)
        #expect((attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid())
    }
}
