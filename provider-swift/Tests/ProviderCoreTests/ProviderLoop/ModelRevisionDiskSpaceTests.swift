import Foundation
import Testing
@testable import ProviderCore

/// A revision that does not fit on the disk waits for free space instead of
/// hashing tens of gigabytes again every few minutes.
@Suite struct ModelRevisionDiskSpaceTests {
    static let full = ModelCatalogError.insufficientDiskSpace(required: 15_000, available: 9_000)

    @Test func aFullDiskIsATypedErrorWithTheSameWords() throws {
        let error = #expect(throws: ModelCatalogError.self) {
            try ModelDownloader.ensureAvailableCapacity(
                at: FileManager.default.temporaryDirectory, requiredBytes: .max)
        }
        guard case .insufficientDiskSpace(let required, let available) = try #require(error) else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(required == .max && available > 0)
        #expect(Self.full.description
            == "download failed: insufficient disk space: need 15000 bytes, available 9000 bytes")
        try ModelDownloader.ensureAvailableCapacity(
            at: FileManager.default.temporaryDirectory, requiredBytes: 1)
    }

    @Test func itWaitsUntilTheMissingSpaceIsFree() async throws {
        let fixture = try await RevisionActivationFixture.make()
        defer { fixture.clean() }
        let loop = fixture.loop
        let entry = fixture.staged.entry
        #expect(await !loop.modelRevisionStillLacksDisk(entry, available: { _ in 1 }))
        await loop.noteModelRevisionFailure(entry, Self.full)
        #expect(await loop.modelRevisionStillLacksDisk(entry, available: { _ in 14_999 }))
        #expect(await loop.modelRevisionStillLacksDisk(entry, available: { _ in 9_000 }))
        #expect(await !loop.modelRevisionStillLacksDisk(entry, available: { _ in 15_000 }))
        // Tried again: only another failure for space makes it wait again.
        #expect(await !loop.modelRevisionStillLacksDisk(entry, available: { _ in 1 }))
    }

    @Test func itAsksTheDiskTheSnapshotsAreOn() async throws {
        let id = "test-org/revision-disk-\(UUID().uuidString)"
        let model = ModelDownloader.cacheModelDirectory(for: id)
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: model)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: model.appendingPathComponent("snapshots"), withDestinationURL: elsewhere)
        let fixture = try await RevisionActivationFixture.make()
        defer { fixture.clean() }
        let entry = CoordinatorMessage.DesiredModelEntry(
            modelName: id, desiredBuild: id, revision: "new", aggregateSHA256: "hash")
        await fixture.loop.noteModelRevisionFailure(entry, Self.full)
        let there = elsewhere.resolvingSymlinksInPath().path
        #expect(await fixture.loop.modelRevisionStillLacksDisk(
            entry, available: { $0.path == there ? 1 : 1_000_000 }))
    }

    @Test func otherFailuresAndAnotherRevisionDoNotWait() async throws {
        let fixture = try await RevisionActivationFixture.make()
        defer { fixture.clean() }
        let loop = fixture.loop
        let entry = fixture.staged.entry
        await loop.noteModelRevisionFailure(entry, ModelCatalogError.downloadFailed("connection lost"))
        await loop.noteModelRevisionFailure(entry, CancellationError())
        #expect(await !loop.modelRevisionStillLacksDisk(entry, available: { _ in 1 }))
        await loop.noteModelRevisionFailure(entry, Self.full)
        let newer = CoordinatorMessage.DesiredModelEntry(
            modelName: entry.modelName, desiredBuild: entry.desiredBuild, revision: "newer",
            aggregateSHA256: "another")
        #expect(await !loop.modelRevisionStillLacksDisk(newer, available: { _ in 1 }))
        // Where the volume does not name its free space, the attempt itself decides.
        for unknown in [nil, 0] as [Int64?] {
            await loop.noteModelRevisionFailure(entry, Self.full)
            #expect(await !loop.modelRevisionStillLacksDisk(entry, available: { _ in unknown }))
        }
    }
}
