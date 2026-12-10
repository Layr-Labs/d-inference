// Copyright © 2026 Eigen Labs.
import Foundation
import ProviderBuildEnvironment
import Testing

@testable import ProviderCore

@Suite("Unenroll's full exit")
struct LocalDataCleanupTests {
    @Test("the full exit removes the saved prefill reference and leaves the folder's other files")
    func fullExitRemovesTheSavedPrefillReference() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-data-cleanup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = BuildEnvironment.current.installDirectory(home: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let reference = PrefillReferenceStore.defaultURL(home: home)
        #expect(reference.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
        #expect(reference.lastPathComponent == PrefillReferenceStore.fileName)
        try Data("{}".utf8).write(to: reference)
        let sibling = root.appendingPathComponent("oom_marker.json")
        try Data("{}".utf8).write(to: sibling)

        // Every other part off: this test must touch nothing outside its home.
        LocalDataCleanup.purge(configDirectory: false, legacyKeyFiles: false, authToken: false,
                               secureEnclaveKey: false, performanceState: true, home: home)

        #expect(!FileManager.default.fileExists(atPath: reference.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
    }

    @Test("performanceState false keeps the saved prefill reference")
    func performanceStateFalseKeepsIt() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-data-cleanup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let reference = PrefillReferenceStore.defaultURL(home: home)
        try FileManager.default.createDirectory(
            at: reference.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: reference)

        LocalDataCleanup.purge(configDirectory: false, legacyKeyFiles: false, authToken: false,
                               secureEnclaveKey: false, performanceState: false, home: home)

        #expect(FileManager.default.fileExists(atPath: reference.path))
    }
}
