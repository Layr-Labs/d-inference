// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

/// macOS ends a process that makes a Core Image context while its folder for GPU
/// programs is missing and can't be made. That can't be shown inside a test
/// process, so these check what the app asks beforehand and what it does then.
@Suite("Core Image's program folder")
struct CoreImageProgramFolderTests {
    private static func withFolder(_ body: (_ app: URL, _ metal: URL) throws -> Void) throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("ci-\(UUID().uuidString)/app")
        try FileManager.default.createDirectory(
            at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer {
            _ = chmod(app.path, 0o700)
            try? FileManager.default.removeItem(at: app.deletingLastPathComponent())
        }
        try body(app, app.appendingPathComponent("com.apple.metal"))
    }

    @Test("A missing folder is made; one that is there is enough, also without write permission")
    func usable() throws {
        try Self.withFolder { app, metal in
            #expect(CoreImageProgramFolder.isUsable(metal))
            var isFolder: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: metal.path, isDirectory: &isFolder) && isFolder.boolValue)
            #expect(chmod(app.path, 0o500) == 0)
            #expect(CoreImageProgramFolder.isUsable(metal))
        }
    }

    @Test("No permission, a file in its place or a dead link: not usable, and usable again once repaired")
    func unusable() throws {
        let files = FileManager.default
        try Self.withFolder { app, metal in
            try files.createDirectory(at: app, withIntermediateDirectories: true)
            for mode: mode_t in [0o500, 0o000] {
                #expect(chmod(app.path, mode) == 0)
                #expect(!CoreImageProgramFolder.isUsable(metal), "\(String(mode, radix: 8))")
            }
            #expect(chmod(app.path, 0o700) == 0)
            #expect(CoreImageProgramFolder.isUsable(metal))
        }
        try Self.withFolder { app, metal in
            try Data("x".utf8).write(to: app)
            #expect(!CoreImageProgramFolder.isUsable(metal))
            try files.removeItem(at: app)
            try files.createSymbolicLink(atPath: app.path, withDestinationPath: "/nowhere/at/all")
            #expect(!CoreImageProgramFolder.isUsable(metal))
            try files.removeItem(at: app)
            #expect(CoreImageProgramFolder.isUsable(metal))
        }
    }

    @Test("A picture is then refused in a way that lets another Mac take it, before anything is drawn")
    func refusal() throws {
        try MediaIngest.requireCoreImage(usable: { true })
        #expect {
            try MediaIngest.requireCoreImage(usable: { false })
        } throws: { error in
            guard case MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable = error else { return false }
            return true
        }
    }

    /// Should a macOS update move the folder, the question would be about the wrong one.
    @Test("Metal keeps its files in the folder the app asks about")
    func metalUsesThisFolder() throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let folder = try #require(CoreImageProgramFolder.folder())
        #expect(CoreImageProgramFolder.isUsable())
        #expect(ImageResizeWarmup.resize(Array(ImageResizeWarmup.photos().prefix(1))) == 2)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: folder.path)).isEmpty, "\(folder.path)")
    }
}
