import Foundation

/// The largest release archive the updater accepts.
///
/// A release archive is about 450 MB. The cap is far above that, so it never
/// stops a real release. It bounds what is ever hashed or handed to
/// extraction (`SelfUpdater.downloadAndVerify`):
///
/// - Before the download, an archive whose server declares a larger
///   `Content-Length` (in its answer to a HEAD request) is refused, so it is
///   never downloaded.
/// - After the download, the download's own declared length and the file's
///   size on disk are checked before the hash and before extraction; a file
///   whose size can't be read is refused.
///
/// A server that declares no length, or a wrong one, can still make the
/// download itself write more than the cap to disk; the size check then
/// deletes it before the hash.
enum UpdateArchiveLimit {
    static let maximumBytes: Int64 = 4 * 1024 * 1024 * 1024

    /// True only when the file's size is known and at most `maximumBytes`.
    /// A size the system can't read is refused.
    static func fits(_ file: URL, maximumBytes: Int64 = maximumBytes) -> Bool {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return Int64(size) <= maximumBytes
    }

    /// False only when a declared length is known and above `maximumBytes`.
    /// An unknown length (`-1`, as `URLResponse.expectedContentLength` reports
    /// it) is not refused here: the downloaded file's size is checked after.
    static func allows(declaredLength: Int64, maximumBytes: Int64 = maximumBytes) -> Bool {
        declaredLength < 0 || declaredLength <= maximumBytes
    }
}
