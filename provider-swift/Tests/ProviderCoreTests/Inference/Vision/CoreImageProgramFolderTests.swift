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

    @Test("Pictures are refused so that another Mac takes them, and come back without a restart once the folder does")
    func picturesComeBack() throws {
        try Self.withFolder { app, metal in
            try Data("x".utf8).write(to: app)
            let folder = CoreImageProgramFolder(metal)
            for _ in 0 ..< 2 {
                #expect {
                    try MediaIngest.requireCoreImage(folder)
                } throws: { error in
                    guard case MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable = error else { return false }
                    // What the coordinator is told: retryable, and nothing against this Mac's text or health.
                    return ProviderLoop.mapInferenceErrorToStatus(error) == 503
                        && ProviderLoop.boundedInferenceErrorReason(from: error, terminalCause: nil, qwen4MoE: true)
                            == .mediaMemoryUnavailable
                }
            }
            try FileManager.default.removeItem(at: app)
            try MediaIngest.requireCoreImage(folder)
            // Core Image has its folder open by now; losing it later refuses nothing.
            try FileManager.default.removeItem(at: app)
            try Data("x".utf8).write(to: app)
            try MediaIngest.requireCoreImage(folder)
        }
        #expect(!CoreImageProgramFolder(nil).isUsable())
    }

    /// Should a macOS update move the folder, the question would be about the wrong one.
    @Test("Metal keeps its files in the folder the app asks about")
    func metalUsesThisFolder() throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let folder = try #require(CoreImageProgramFolder.folder())
        #expect(CoreImageProgramFolder.shared.isUsable())
        #expect(ImageResizeWarmup.resize(Array(ImageResizeWarmup.photos().prefix(1))) == 2)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: folder.path)).isEmpty, "\(folder.path)")
        // The installed app has an identifier, this process may not.
        let own = try #require(CoreImageProgramFolder.folder(identifier: "io.darkbloom.provider"))
        #expect(own.path.hasSuffix("/C/io.darkbloom.provider/com.apple.metal"))
    }
}
