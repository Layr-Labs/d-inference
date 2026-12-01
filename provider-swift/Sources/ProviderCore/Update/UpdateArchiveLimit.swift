import Foundation

/// The largest release archive the updater accepts.
///
/// A release archive is about 450 MB. The cap is far above that, so it never
/// stops a real release, but it bounds what a download may leave on disk and
/// what is ever handed to extraction. It is checked before the archive's hash
/// and before extraction (`SelfUpdater.downloadAndVerify`).
enum UpdateArchiveLimit {
    static let maximumBytes: Int64 = 4 * 1024 * 1024 * 1024

    /// False only when the file's size is known and above `maximumBytes`.
    static func fits(_ file: URL, maximumBytes: Int64 = maximumBytes) -> Bool {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return true }
        return Int64(size) <= maximumBytes
    }
}
