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
final class CoreImageProgramFolder: @unchecked Sendable {
    /// Of this process.
    static let shared = CoreImageProgramFolder(folder())

    let url: URL?
    private let lock = NSLock()
    private var ready = false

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
