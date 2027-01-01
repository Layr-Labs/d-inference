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

    // MARK: Replacing a damaged folder

    private static var files: FileManager { .default }

    /// The folder's own number on the disk: a rename keeps it, a copy or a new one has another.
    private static func number(_ url: URL) throws -> UInt64 {
        var info = stat()
        try #require(lstat(url.path, &info) == 0, "\(url.lastPathComponent)")
        return info.st_ino
    }

    private enum Damage: CaseIterable {
        case file, deadLink, linkToClosedFolder, readOnly, noAccess, innerFile, innerReadOnly, innerDeadLink

        /// Whether Core Image would end the process with it.
        var refusesPictures: Bool { ![.innerFile, .innerReadOnly].contains(self) }
    }

    private static func damage(_ app: URL, _ damage: Damage, elsewhere: URL) throws {
        let metal = app.appendingPathComponent("com.apple.metal")
        switch damage {
        case .file: try Data("x".utf8).write(to: app)
        case .deadLink: try files.createSymbolicLink(atPath: app.path, withDestinationPath: "/nowhere/at/all")
        case .linkToClosedFolder: try files.createSymbolicLink(at: app, withDestinationURL: elsewhere)
        case .readOnly, .noAccess, .innerReadOnly, .innerFile, .innerDeadLink:
            try files.createDirectory(at: app, withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: app.appendingPathComponent("Cache.db"))
            switch damage {
            case .innerFile: try Data("x".utf8).write(to: metal)
            case .innerDeadLink: try files.createSymbolicLink(atPath: metal.path, withDestinationPath: "/nowhere")
            case .innerReadOnly:
                try files.createDirectory(at: metal, withIntermediateDirectories: true)
                #expect(chmod(metal.path, 0o500) == 0)
            default: #expect(chmod(app.path, damage == .readOnly ? 0o500 : 0o000) == 0)
            }
        }
    }

    /// A cache folder of its own, `elsewhere` outside it, and every permission back at the end.
    private static func withCache(_ body: (_ cache: URL, _ app: URL, _ elsewhere: URL) throws -> Void) throws {
        let root = files.temporaryDirectory.appendingPathComponent("folder-\(UUID().uuidString)")
        let cache = root.appendingPathComponent("C"), elsewhere = root.appendingPathComponent("elsewhere")
        for url in [cache, elsewhere] { try files.createDirectory(at: url, withIntermediateDirectories: true) }
        try Data("the owner's".utf8).write(to: elsewhere.appendingPathComponent("photo"))
        #expect(chmod(elsewhere.path, 0o500) == 0)
        let app = cache.appendingPathComponent("io.darkbloom.test")
        defer {
            for url in [cache, elsewhere, app, app.appendingPathExtension("unusable")] {
                for path in [url.path, url.appendingPathComponent("com.apple.metal").path] {
                    _ = lchflags(path, 0)
                    _ = lchmod(path, 0o700)
                }
            }
            try? files.removeItem(at: root)
        }
        try body(cache, app, elsewhere)
    }

    @Test("A damaged folder is set aside whole and a new one takes its place; a link's own target stays untouched")
    func replaces() throws {
        for damage in Damage.allCases {
            try Self.withCache { cache, app, elsewhere in
                try Self.damage(app, damage, elsewhere: elsewhere)
                let metal = app.appendingPathComponent("com.apple.metal"), before = try Self.number(app)
                #expect(CoreImageProgramFolder.trouble(metal) == (damage.refusesPictures ? .missing : .closed), "\(damage)")
                #expect(CoreImageProgramFolder.isUsable(metal) == !damage.refusesPictures, "\(damage)")
                let old = try #require(CoreImageProgramFolder.replaceDamaged(metal), "\(damage)")
                #expect(old.lastPathComponent == "io.darkbloom.test.unusable")
                #expect(try Self.number(old) == before, "\(damage)")
                #expect(CoreImageProgramFolder.trouble(metal) == nil && CoreImageProgramFolder.isUsable(metal), "\(damage)")
                try Data("a program".utf8).write(to: metal.appendingPathComponent("functions.data"))
                #expect(try Self.files.contentsOfDirectory(atPath: cache.path).count == 2)
                if ![.file, .deadLink, .linkToClosedFolder].contains(damage) {
                    _ = chmod(old.path, 0o700)
                    #expect(try Data(contentsOf: old.appendingPathComponent("Cache.db")) == Data("kept".utf8))
                }
                #expect(try Self.files.contentsOfDirectory(atPath: elsewhere.path) == ["photo"])
                #expect(access(elsewhere.path, W_OK) != 0, "\(damage)")
            }
        }
    }

    @Test("A healthy or missing folder, and any other name, is left as it is")
    func leavesHealthyFolders() throws {
        try Self.withCache { cache, app, _ in
            let metal = app.appendingPathComponent("com.apple.metal")
            #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil)
            #expect(try Self.files.contentsOfDirectory(atPath: cache.path).isEmpty)
            try Self.files.createDirectory(at: app, withIntermediateDirectories: true)
            #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil && CoreImageProgramFolder.trouble(metal) == nil)
            #expect(CoreImageProgramFolder.isUsable(metal))
            let before = try [Self.number(app), Self.number(metal)]
            #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil && CoreImageProgramFolder.trouble(metal) == nil)
            #expect(try [Self.number(app), Self.number(metal)] == before)
            #expect(try Self.files.contentsOfDirectory(atPath: cache.path) == ["io.darkbloom.test"])
        }
        // An owner may keep the folder on another disk: a link that works is no damage.
        try Self.withCache { cache, app, elsewhere in
            #expect(chmod(elsewhere.path, 0o700) == 0)
            try Self.files.createSymbolicLink(at: app, withDestinationURL: elsewhere)
            let metal = app.appendingPathComponent("com.apple.metal")
            #expect(CoreImageProgramFolder.isUsable(metal) && CoreImageProgramFolder.trouble(metal) == nil)
            #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil)
            #expect(try Self.files.contentsOfDirectory(atPath: cache.path) == ["io.darkbloom.test"])
        }
        // Without an identifier Metal uses `com.apple.metal` of all such programs.
        try Self.withCache { cache, _, _ in
            for name in ["com.apple.metal", "com.example.app/com.apple.metal"] {
                let metal = cache.appendingPathComponent(name)
                try Self.files.createDirectory(at: metal, withIntermediateDirectories: true)
                #expect(chmod(metal.path, 0o500) == 0)
                #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil, "\(name)")
                #expect(chmod(metal.path, 0o700) == 0)
            }
        }
    }

    @Test("With one set aside already, no permission in the cache, or a refused rename, nothing changes")
    func changesNothingOtherwise() throws {
        try Self.withCache { cache, app, elsewhere in
            try Self.damage(app, .file, elsewhere: elsewhere)
            let metal = app.appendingPathComponent("com.apple.metal"), old = app.appendingPathExtension("unusable")
            #expect(CoreImageProgramFolder.replaceDamaged(metal)?.path == old.path)
            try Self.files.removeItem(at: metal)
            #expect(chmod(app.path, 0o500) == 0)
            let before = try [Self.number(app), Self.number(old)]
            #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil)
            #expect(try [Self.number(app), Self.number(old)] == before)
        }
        try Self.withCache { cache, app, elsewhere in
            try Self.damage(app, .file, elsewhere: elsewhere)
            let metal = app.appendingPathComponent("com.apple.metal"), before = try Self.number(app)
            #expect(chmod(cache.path, 0o500) == 0)
            #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil)
            #expect(chmod(cache.path, 0o700) == 0)
            #expect(lchflags(app.path, UInt32(UF_IMMUTABLE)) == 0)
            #expect(CoreImageProgramFolder.replaceDamaged(metal) == nil)
            #expect(try Self.number(app) == before)
            #expect(try Self.files.contentsOfDirectory(atPath: cache.path) == ["io.darkbloom.test"])
        }
    }

    @Test("A start repairs once, says what it did or what the owner can do, and `0` leaves everything as it is")
    func prepares() throws {
        func said(_ folder: CoreImageProgramFolder, _ environment: [String: String] = [:]) -> [String] {
            var lines: [String] = []
            folder.prepare(environment: environment) { lines.append($0) }
            return lines
        }
        try Self.withCache { cache, app, elsewhere in
            let metal = app.appendingPathComponent("com.apple.metal")
            #expect(said(CoreImageProgramFolder(metal)).isEmpty)
            #expect(CoreImageProgramFolder.isUsable(metal))
            try Self.files.removeItem(at: app)
            try Self.damage(app, .file, elsewhere: elsewhere)
            let off = said(CoreImageProgramFolder(metal), [CoreImageProgramFolder.repairKey: "0"])
            #expect(off.count == 1 && off[0].contains("pictures are off") && off[0].contains(metal.path))
            #expect(try Self.files.contentsOfDirectory(atPath: cache.path) == ["io.darkbloom.test"])
            let folder = CoreImageProgramFolder(metal), lines = said(folder)
            #expect(lines.count == 1 && lines[0].contains("io.darkbloom.test.unusable") && lines[0].contains("nothing was deleted"))
            #expect(folder.isUsable())
            // Damaged again while it runs: left to the next start, which finds one set aside already.
            #expect(chmod(metal.path, 0o500) == 0)
            #expect(said(folder).isEmpty)
            let next = said(CoreImageProgramFolder(metal))
            #expect(next.count == 1 && next[0].contains("Text and pictures work as usual"))
            #expect(CompiledProgramsFolder.notice(metal) == next[0])
            #expect(chmod(metal.path, 0o700) == 0)
            #expect(CompiledProgramsFolder.notice(metal) == nil)
        }
        #expect(said(CoreImageProgramFolder(nil)).count == 1)
        let key = CoreImageProgramFolder.repairKey
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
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
