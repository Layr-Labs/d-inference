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
}
