// Copyright © 2026 Eigen Labs.

import DarkbloomClusterProtocol
import Foundation
import Testing
@testable import ProviderCore

/// The two-Mac prefix cache's SSD key: each `cluster worker-owner` process's
/// own random key, held only in memory, sent to its rank on the rank's input
/// and never derived from the product's persistent key. None of these tests
/// touches the keychain or the Secure Enclave.
@Suite("Cluster prefix SSD owner key")
struct ClusterPrefixSSDOwnerKeyTests {
    /// One key for the owner process, whatever the directory: the rank's
    /// records last this owner's session and no longer.
    @Test func ownerKeyIsThisProcessKeyForEveryDirectory() throws {
        try withDeviceDirectories(["first", "second"]) { directories in
            let keys = directories.map { DistributedInstalledPrefixSSD.ownerKey(deviceDirectory: $0) }
                + directories.map { DistributedInstalledPrefixSSD.ownerKey(deviceDirectory: $0) }
            #expect(Set(keys) == [DistributedInstalledPrefixSSD.processKey])
            #expect(DistributedInstalledPrefixSSD.processKey.count == 32)
            #expect(DistributedInstalledPrefixSSD.processKey != Data(count: 32))
        }
    }

    /// No key file is created, and one an earlier build left on disk is
    /// deleted, never used.
    @Test func ownerKeyIsNeverAFile() throws {
        try withDeviceDirectories(["empty", "written"]) { directories in
            let earlier = directories[1].appendingPathComponent(DistributedInstalledPrefixSSD.earlierKeyFileName)
            let earlierKey = Data(repeating: 0xAB, count: 32)
            try Data((earlierKey.map { String(format: "%02x", $0) }.joined() + "\n").utf8).write(to: earlier)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: earlier.path)
            for directory in directories {
                let key = DistributedInstalledPrefixSSD.ownerKey(deviceDirectory: directory)
                #expect(key == DistributedInstalledPrefixSSD.processKey)
                #expect(key != earlierKey)
            }
            #expect(!FileManager.default.fileExists(atPath: directories[0]
                .appendingPathComponent(DistributedInstalledPrefixSSD.earlierKeyFileName).path))
            #expect(!FileManager.default.fileExists(atPath: earlier.path))
        }
    }

    /// The key goes to the rank exactly when the tier is on, and never into
    /// the rank's environment.
    @Test func keyIsSentOnlyWhileTheTierIsOn() throws {
        try withDeviceDirectories(["device"]) { directories in
            let home = directories[0].deletingLastPathComponent(), device = directories[0]
            let settings = ClusterPrefixCacheSettings.builtIn(home: home)
            func key(_ owner: [String: String], cacheOff: Bool = false,
                     settings: ClusterPrefixCacheSettings = settings) -> Data? {
                DistributedInstalledPrefixSSD.key(home: home, deviceDirectory: device, ownerEnvironment: owner,
                    prefixCacheOff: cacheOff, settings: settings)
            }
            #expect(key([:]) == DistributedInstalledPrefixSSD.processKey)
            #expect(key([DistributedInstalledPrefixSSD.switchName: "off"]) == nil)
            #expect(key([:], cacheOff: true) == nil)
            #expect(key([:], settings: .init(root: settings.root, prefixCacheEnabled: false)) == nil)
            let environment = DistributedInstalledPrefixSSD.environment(home: home, deviceDirectory: device,
                ownerEnvironment: [:], prefixCacheOff: false, settings: settings)
            let hex = DistributedInstalledPrefixSSD.processKey.map { String(format: "%02x", $0) }.joined()
            #expect(environment[DistributedInstalledPrefixSSD.directoryName] == settings.root.path)
            #expect(!environment.keys.contains { $0.hasPrefix("DARKBLOOM_CLUSTER_PREFIX_SSD_KEY") })
            #expect(!environment.values.contains { $0.lowercased().contains(hex) })
        }
    }

    /// The rank's input line from fixed key material: bound to the epoch and
    /// rank, refused at another length, and redacted in descriptions.
    @Test func inputLineFromFixedKeyMaterialIsBoundAndRedacted() throws {
        let fixed = Data((0..<32).map { UInt8(0xA0 ^ $0) })
        let epoch = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000016"))
        for key in [fixed, DistributedInstalledPrefixSSD.processKey] {
            let line = try ClusterWorkerCodec.encode(ClusterWorkerPrefixSSDKey(membershipEpoch: epoch, rank: 1, key: key))
            let decoded = try ClusterWorkerCodec.decodePrefixSSDKey(line)
            #expect(decoded.key == key && decoded.membershipEpoch == epoch && decoded.rank == 1)
            let hex = key.map { String(format: "%02x", $0) }.joined()
            #expect(!String(describing: decoded).lowercased().contains(hex))
            #expect(!String(reflecting: decoded).contains(key.base64EncodedString()))
        }
        #expect(throws: (any Error).self) {
            try ClusterWorkerPrefixSSDKey(membershipEpoch: epoch, rank: 0, key: fixed.prefix(31))
        }
    }

    /// The owner path never reaches the product's persistent key hierarchy:
    /// no cluster owner source names the SSD tier's key loader or the Secure
    /// Enclave key that unwraps it.
    @Test func ownerSourcesNeverNameThePersistentKey() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let installed = sources.appendingPathComponent("ProviderCore/Inference/Distributed/Installed", isDirectory: true)
        var files = try FileManager.default.contentsOfDirectory(at: installed, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        files.append(sources.appendingPathComponent("darkbloom/ClusterWorkerOwnerCommand.swift"))
        #expect(files.count > 10)
        let forbidden = ["SSDCacheKeyMaterial", "PersistentEnclaveKey", "SecureEnclaveKeyWrapping", "ClusterPrefixSSDKeyMaterial"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for name in forbidden {
                #expect(!text.contains(name), "\(file.lastPathComponent) names \(name)")
            }
        }
    }

    /// Owner-only directories under a resolved temporary root: the device
    /// directory check refuses a path reached through a link (/var).
    private func withDeviceDirectories(_ names: [String], _ body: ([URL]) throws -> Void) throws {
        let temporary = FileManager.default.temporaryDirectory.path
        let resolved = realpath(temporary, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) }
            ?? temporary
        let root = URL(fileURLWithPath: resolved, isDirectory: true)
            .appendingPathComponent("prefix-owner-key-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directories = names.map { root.appendingPathComponent($0, isDirectory: true) }
        for directory in directories {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try body(directories)
    }
}
