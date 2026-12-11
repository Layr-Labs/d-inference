import Foundation
import Testing
@testable import ProviderCore

extension SelfUpdater.ReleaseCheck {
    /// The standard tries and bounds, neither pausing between tries nor logging them: for updaters whose coordinator
    /// isn't there (`http://127.0.0.1:1`), whose checks fail without an answer.
    static let withoutPauses = Self(pause: { _ in }, log: { _ in })
}

struct UpdateRecoveryFixture {
    let root: URL
    let installRoot: URL
    let tarball: URL
    let artifact: Data
    let release: ReleaseInfo
    let oldVersion: String
    let newVersion: String
    private let preservedFiles: [String: String] = [
        "provider.toml": "provider-config",
        "auth-token": "provider-token",
        "loaded-models.json": "[\"model-a\"]",
        "models/model-a/cache.bin": "model-cache",
        "io.darkbloom.provider.plist": "launchd-selection",
    ]

    init(
        oldVersion: String = "1.0.0",
        newVersion: String = "2.0.0"
    ) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent(
            "update-recovery-\(UUID().uuidString)",
            isDirectory: true
        )
        installRoot = root.appendingPathComponent("install", isDirectory: true)
        tarball = root.appendingPathComponent("release.tar.gz")
        self.oldVersion = oldVersion
        self.newVersion = newVersion

        try Self.writeApp(version: oldVersion, root: installRoot)
        try Self.writeCanonicalLinks(root: installRoot)
        for (relativePath, contents) in preservedFiles {
            let file = installRoot.appendingPathComponent(relativePath)
            try fm.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(contents.utf8).write(to: file)
        }

        let identity = BuildEnvironment.current
        let releaseSource = root.appendingPathComponent("release-source", isDirectory: true)
        let flatBin = releaseSource.appendingPathComponent("bin", isDirectory: true)
        try Self.writeApp(version: newVersion, root: releaseSource)
        try fm.createDirectory(at: flatBin, withIntermediateDirectories: true)
        let appBin = releaseSource.appendingPathComponent("\(identity.appBundleName)/Contents/MacOS")
        // Flat verifier copies preserve the coordinator release-artifact contract names
        // even when the app bundle executable uses a dev/staging build identity.
        for (appName, flatName) in [
            (identity.cliName, "darkbloom"),
            (identity.enclaveName, "darkbloom-enclave"),
            ("mlx.metallib", "mlx.metallib"),
        ] {
            try fm.copyItem(
                at: appBin.appendingPathComponent(appName),
                to: flatBin.appendingPathComponent(flatName)
            )
        }

        try Self.runTar(source: releaseSource, destination: tarball)
        artifact = try Data(contentsOf: tarball)
        release = ReleaseInfo(
            version: newVersion,
            platform: "macos-arm64",
            url: "mock://release-artifact",
            bundleHash: sha256Hex(artifact),
            binaryHash: sha256Hex(try Data(contentsOf: flatBin.appendingPathComponent("darkbloom"))),
            metallibHash: sha256Hex(try Data(contentsOf: flatBin.appendingPathComponent("mlx.metallib")))
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func updater(baseURL: URL) -> SelfUpdater {
        SelfUpdater(
            coordinatorBaseURL: baseURL.absoluteString,
            installRoot: installRoot,
            verifyCodeSignatures: false,
            currentVersion: oldVersion,
            now: { 100 }
        )
    }

    func mockReleaseFixture() -> MockReleaseFixture {
        MockReleaseFixture(
            version: release.version,
            platform: release.platform,
            url: release.url,
            bundleHash: release.bundleHash,
            binaryHash: release.binaryHash,
            metallibHash: release.metallibHash
        )
    }

    var appBundleURL: URL {
        installRoot.appendingPathComponent(BuildEnvironment.current.appBundleName)
    }

    var liveBinaryURL: URL {
        appBundleURL.appendingPathComponent("Contents/MacOS/\(BuildEnvironment.current.cliName)")
    }

    var liveEnclaveURL: URL {
        appBundleURL.appendingPathComponent("Contents/MacOS/\(BuildEnvironment.current.enclaveName)")
    }

    var liveMetallibURL: URL {
        appBundleURL.appendingPathComponent("Contents/MacOS/mlx.metallib")
    }

    var predecessorBinaryURL: URL {
        let identity = BuildEnvironment.current
        return installRoot.appendingPathComponent(
            "recovery/predecessor/\(identity.appBundleName)/Contents/MacOS/\(identity.cliName)")
    }

    var predecessorEnclaveURL: URL {
        let identity = BuildEnvironment.current
        return installRoot.appendingPathComponent(
            "recovery/predecessor/\(identity.appBundleName)/Contents/MacOS/\(identity.enclaveName)")
    }

    func liveBinaryContents() throws -> String {
        try String(contentsOf: liveBinaryURL, encoding: .utf8)
    }

    func persistentStateIsIntact() throws -> Bool {
        for (relativePath, expected) in preservedFiles {
            let contents = try String(
                contentsOf: installRoot.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            if contents != expected { return false }
        }
        return true
    }

    static func writeApp(version: String, root: URL) throws {
        let identity = BuildEnvironment.current
        let fm = FileManager.default
        let contents = root.appendingPathComponent("\(identity.appBundleName)/Contents")
        let appBin = contents.appendingPathComponent("MacOS")
        try fm.createDirectory(at: appBin, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: contents.appendingPathComponent("Info.plist"))
        try Data("\(version)-darkbloom".utf8).write(to: appBin.appendingPathComponent(identity.cliName))
        try Data("\(version)-enclave".utf8).write(to: appBin.appendingPathComponent(identity.enclaveName))
        try Data("\(version)-metallib".utf8).write(to: appBin.appendingPathComponent("mlx.metallib"))
    }

    static func writeCanonicalLinks(root: URL) throws {
        let identity = BuildEnvironment.current
        let fm = FileManager.default
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let appBin = "../\(identity.appBundleName)/Contents/MacOS"
        try fm.createSymbolicLink(
            atPath: bin.appendingPathComponent(identity.cliName).path,
            withDestinationPath: "\(appBin)/\(identity.cliName)"
        )
        try fm.createSymbolicLink(
            atPath: bin.appendingPathComponent(identity.enclaveName).path,
            withDestinationPath: "\(appBin)/\(identity.enclaveName)"
        )
        try fm.createSymbolicLink(
            atPath: bin.appendingPathComponent("mlx.metallib").path,
            withDestinationPath: "\(appBin)/mlx.metallib"
        )
    }

    private static func runTar(source: URL, destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["czf", destination.path, "-C", source.path, "."]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// One-shot latch for fault injectors: the first `claim()` wins, replays
/// (e.g. transaction recovery through the same store) do not re-fire.
final class OneShotFault: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func claim() -> Bool {
        lock.withLock {
            guard !fired else { return false }
            fired = true
            return true
        }
    }
}

final class RecoveryRestartCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.withLock { storage }
    }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }
}
