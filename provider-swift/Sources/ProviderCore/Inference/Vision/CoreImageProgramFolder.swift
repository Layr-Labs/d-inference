// Copyright © 2026 Eigen Labs.

import Foundation

/// Whether macOS can keep this app's GPU programs where Core Image needs them.
///
/// Making a `CIContext` opens Apple's own program archive, and Metal notes its
/// use in `com.apple.metal`, in this app's folder of the user's cache. If that
/// folder is missing and can't be made (full disk, no permission, a file in
/// its place), Metal puts a nil path into an array. The exception is thrown
/// inside a `dispatch_once`, so nothing can catch it and the process ends
/// (macOS 27.2). A folder that exists is enough, also on a full disk or without
/// write permission. So the app looks before anything draws with Core Image.
///
/// Metal keeps every compiled program there. Where it can't, each start compiles
/// them again: 53 seconds instead of 12 for Qwen4 on an M5 Ultra. Core Image then
/// also draws pictures slightly differently, so an answer can come out differently.
/// So a damaged folder is replaced when a serving start begins (`prepare`). It has to
/// be before the process first asks for its GPU: Metal looks at the folder then, and
/// one replaced later only helps the next start in full.
final class CoreImageProgramFolder: @unchecked Sendable {
    /// Of this process.
    static let shared = CoreImageProgramFolder(folder())

    let url: URL?
    private let lock = NSLock()
    private var ready = false
    private var prepared = false

    init(_ url: URL?) { self.url = url }

    var name: String { url?.path ?? "the user's cache folder" }

    /// Makes the folder if it is missing, as Metal would. Asked again at every
    /// request until it once answers yes, so pictures come back without a restart;
    /// from then on Core Image has what it needs.
    func isUsable() -> Bool {
        lock.withLock {
            if !ready { ready = url.map(Self.isUsable) ?? false }
            return ready
        }
    }

    /// On unless exactly `0`.
    static let repairKey = "DARKBLOOM_PROGRAM_FOLDER_REPAIR"

    /// Once per process, it replaces a damaged folder, and says so where macOS still
    /// can't store programs.
    func prepare(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        say: (String) -> Void = { FileHandle.standardError.write(Data("\($0)\n".utf8)) }
    ) {
        lock.withLock {
            guard !prepared else { return }
            prepared = true
            if environment[Self.repairKey] != "0", let url, let old = Self.replaceDamaged(url) {
                say("macOS couldn't store this app's compiled programs. Its folder was replaced by a new one; "
                    + "the old one is now \(old.path), nothing was deleted.")
                return
            }
            var trouble: Trouble? = .missing
            if let url, Self.isUsable(url) { trouble = Self.trouble(url) }
            if let trouble { say(trouble.notice(name)) }
        }
    }

    enum Trouble: Sendable {
        /// Missing, and macOS can't make it: pictures are refused.
        case missing
        /// There, but nothing can be stored in it: pictures work.
        case closed

        func notice(_ folder: String) -> String {
            let start = "macOS can't store this app's compiled programs in \(folder)."
            return switch self {
            case .missing:
                "Starts take about a minute or longer and pictures are off: \(start) Free up disk space or repair "
                    + "the folder's permissions, then pictures come back by themselves. Text works as usual."
            case .closed:
                "Starts take about a minute or longer: \(start) Repair the folder's permissions. "
                    + "Text and pictures work as usual."
            }
        }
    }

    /// Only looks. Nil for a folder macOS can store programs in, or can make.
    static func trouble(_ folder: URL) -> Trouble? {
        if FileManager.default.fileExists(atPath: folder.path) { return isOpen(folder) ? nil : .closed }
        if isThere(folder) { return .missing }
        let app = folder.deletingLastPathComponent()
        let parent = isThere(app) ? app : app.deletingLastPathComponent()
        return isOpen(parent) && hasRoom(parent) ? nil : .missing
    }

    /// Swaps what lies under this app's own name in the user's cache for a new folder if
    /// macOS can't store anything in it, and returns where the old one is now. It is
    /// renamed, never deleted, and a link is moved itself, not what it points to. The new
    /// folder is made first, under the name the old one gets: with a full disk, without
    /// permission, or if an old one lies there already, that fails and nothing has changed.
    static func replaceDamaged(_ folder: URL) -> URL? {
        let app = folder.deletingLastPathComponent()
        guard app.lastPathComponent.hasPrefix("io.darkbloom."), isDamaged(folder) else { return nil }
        let old = app.appendingPathExtension("unusable")
        let inner = old.appendingPathComponent(folder.lastPathComponent)
        guard mkdir(old.path, 0o755) == 0 else { return nil }
        guard mkdir(inner.path, 0o755) == 0, isDamaged(folder),
            renamex_np(old.path, app.path, UInt32(RENAME_SWAP)) == 0
        else {
            // Both are this call's own and empty; `rmdir` takes nothing else.
            rmdir(inner.path)
            rmdir(old.path)
            return nil
        }
        return old
    }

    /// Something lies there that macOS can't store programs in. False where nothing does.
    private static func isDamaged(_ folder: URL) -> Bool {
        let app = folder.deletingLastPathComponent()
        return isThere(app) && (!isOpen(app) || isThere(folder) && !isOpen(folder))
    }

    /// A file, a folder or a link, also one that points nowhere.
    private static func isThere(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// A folder, also behind a link, in which this user can make files.
    private static func isOpen(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
            && access(url.path, W_OK | X_OK) == 0
    }

    private static func hasRoom(_ url: URL) -> Bool {
        var volume = statfs()
        return statfs(url.path, &volume) != 0 || UInt64(volume.f_bavail) * UInt64(volume.f_bsize) > 1 << 20
    }

    static func isUsable(_ folder: URL) -> Bool {
        let files = FileManager.default
        if files.fileExists(atPath: folder.path) { return true }
        return (try? files.createDirectory(at: folder, withIntermediateDirectories: true)) != nil
    }

    /// Metal's folder for this process: in the one named by its bundle identifier, or
    /// straight in the user's cache for a program without one.
    static func folder(identifier: String? = Bundle.main.bundleIdentifier) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count) > 0 else { return nil }
        let cache = URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
        return (identifier.map { cache.appendingPathComponent($0, isDirectory: true) } ?? cache)
            .appendingPathComponent("com.apple.metal", isDirectory: true)
    }
}

/// The folder for compiled GPU programs, for the command line.
public enum CompiledProgramsFolder {
    /// For a start that serves, before anything in the process asks for the GPU.
    public static func prepareAtLaunch(serving: Bool) {
        if serving { CoreImageProgramFolder.shared.prepare() }
    }

    /// What the owner should know about the installed app's folder; nil if macOS can store
    /// programs in it. By name: started through the link in `~/.darkbloom/bin`, a command
    /// doesn't know its app's identifier.
    public static func notice() -> String? {
        CoreImageProgramFolder.folder(identifier: SignedReleaseIdentity.identifier).flatMap(notice)
    }

    static func notice(_ folder: URL) -> String? {
        CoreImageProgramFolder.trouble(folder)?.notice(folder.path)
    }
}
