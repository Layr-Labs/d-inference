import Foundation
import Testing
@testable import ProviderCore

@Suite struct ClusterSetupModelFoldersTests {
    @Test func firstPlanCreatesManagedStoreAndReturnsAnEmptyInventory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("cache/darkbloom-cluster-models", isDirectory: true)
        let models = try ClusterSetupModelFolders.list(parent: store, createManagedStore: true)
        #expect(models.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.path).isEmpty)
    }

    @Test func firstPlanDoesNotCreateAnUnmanagedStore() throws {
        let store = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        #expect(throws: (any Error).self) { try ClusterSetupModelFolders.list(parent: store) }
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }

    @Test func missingExternalVolumeIsNotRecreatedOnBootDisk() {
        let mount = URL(fileURLWithPath: "/Volumes", isDirectory: true)
            .appendingPathComponent("darkbloom-test-\(UUID().uuidString)", isDirectory: true)
        let store = mount.appendingPathComponent("darkbloom-cluster-models", isDirectory: true)
        #expect(throws: ClusterSetupFailure.self) {
            try ClusterSetupModelFolders.list(parent: store, createManagedStore: true)
        }
        #expect(!FileManager.default.fileExists(atPath: mount.path))
    }

    @Test func aFileInPlaceOfTheManagedStoreIsNotReplaced() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let marker = Data("keep me".utf8)
        try marker.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(throws: (any Error).self) {
            try ClusterSetupModelFolders.list(parent: file, createManagedStore: true)
        }
        #expect(try Data(contentsOf: file) == marker)
    }

    @Test func anExistingStoreKeepsItsModelsFilesAndMode() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("darkbloom-cluster-models", isDirectory: true)
        let folder = store.appendingPathComponent("fixture-model", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let digest = String(repeating: "a", count: 64)
        let manifest = Data(#"{"aggregate_sha256":"\#(digest)","model_id":"fixture/model","total_size_bytes":4096,"version":"1"}"#.utf8)
        let weights = Data(repeating: 7, count: 4096)
        try manifest.write(to: folder.appendingPathComponent("manifest.json"))
        try weights.write(to: folder.appendingPathComponent("model.safetensors"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path)

        let models = try ClusterSetupModelFolders.list(parent: store, createManagedStore: true)

        #expect(models.map(\.folder) == ["fixture-model"])
        #expect(try Data(contentsOf: folder.appendingPathComponent("manifest.json")) == manifest)
        #expect(try Data(contentsOf: folder.appendingPathComponent("model.safetensors")) == weights)
        let mode = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
    }

    @Test func aStoreThatCannotBeWrittenIsNotCreated() throws {
        guard geteuid() != 0 else { return } // Root ignores the folder permission used here.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let locked = root.appendingPathComponent("read-only", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let store = locked.appendingPathComponent("darkbloom-cluster-models", isDirectory: true)

        #expect(throws: (any Error).self) {
            try ClusterSetupModelFolders.list(parent: store, createManagedStore: true)
        }
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }
}
