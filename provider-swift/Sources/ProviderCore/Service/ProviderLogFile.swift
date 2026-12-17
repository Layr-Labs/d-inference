import Darwin
import Foundation

/// `~/.darkbloom/provider.log`, the provider job's stdout and stderr
/// (`LaunchAgent.logPath`), is owner-only (0600). launchd creates the file
/// with the job's umask and leaves an existing file's mode as it is, so the
/// install creates it owner-only (`prepare`), and the serving process makes
/// its own standard streams' file owner-only (`restrictStandardStreams`),
/// which also covers a file an earlier version left readable by others.
///
/// This keeps other local users out. It does not keep the Mac's owner out:
/// what the file may hold is limited by the release build's fixed log lines
/// (`ProviderLogRedaction`).
public enum ProviderLogFile {
    /// Creates the file at `url` owner-only when absent, and makes an existing
    /// regular file of this user's owner-only. A link, or a file this user
    /// does not own, is left alone. Best-effort: false when it is not owner-only.
    /// `O_NONBLOCK`: a FIFO at the path fails the open rather than holding the
    /// install until a reader appears.
    @discardableResult
    public static func prepare(at url: URL) -> Bool {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return restrict(descriptor)
    }

    /// Makes the file behind stdout and stderr owner-only when it is a regular
    /// file of this user's (launchd's log); a terminal or pipe is left alone.
    public static func restrictStandardStreams() {
        restrict(STDOUT_FILENO)
        restrict(STDERR_FILENO)
    }

    /// The permission bits of the file at `url`, not following a link; nil
    /// when there is no such file.
    public static func permissions(at url: URL) -> mode_t? {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return nil }
        return status.st_mode & 0o7777
    }

    /// Whether `permissions` keep other users out.
    public static func isOwnerOnly(_ permissions: mode_t) -> Bool { permissions & 0o077 == 0 }

    @discardableResult
    static func restrict(_ descriptor: Int32) -> Bool {
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == geteuid() else { return false }
        if isOwnerOnly(status.st_mode) { return true }
        return fchmod(descriptor, 0o600) == 0
    }
}
