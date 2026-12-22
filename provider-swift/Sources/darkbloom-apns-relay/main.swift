#if os(macOS)
import AppKit
import Darwin
import Foundation

// Keep this wire format in step with ProviderCore's APNsRelayMessage, and the
// socket variable with `APNsRelayHelperLauncher.socketEnvironmentKey`. The relay
// executable deliberately has no dependency on the serving package.
private enum Message: Codable {
    case deviceToken(String)
    case registrationFailed(String)
    case remoteNotification(Data)
}

private func connectToProvider(_ path: String) -> Int32 {
    let parentPID = getppid()
    let bytes = path.utf8CString
    guard parentPID > 1, path.hasPrefix("/"), !path.utf8.contains(0), bytes.count <= 104 else { _exit(78) }
    let url = URL(fileURLWithPath: path)
    let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { _exit(78) }
    defer { close(directory) }
    var parent = stat()
    var socketFile = stat()
    guard fstat(directory, &parent) == 0, parent.st_uid == geteuid(), parent.st_mode & 0o777 == 0o700,
          fstatat(directory, url.lastPathComponent, &socketFile, AT_SYMLINK_NOFOLLOW) == 0,
          socketFile.st_uid == geteuid(), socketFile.st_mode & S_IFMT == S_IFSOCK,
          socketFile.st_mode & 0o777 == 0o600 else { _exit(78) }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { _exit(78) }
    var noSignal: Int32 = 1
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
        _exit(78)
    }
    var address = sockaddr_un()
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
    }
    var credential = xucred()
    var length = socklen_t(MemoryLayout.size(ofValue: credential))
    guard connected == 0, getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &credential, &length) == 0,
          length == MemoryLayout.size(ofValue: credential), credential.cr_uid == geteuid() else { _exit(78) }
    var peerPID: pid_t = 0
    length = socklen_t(MemoryLayout.size(ofValue: peerPID))
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &length) == 0,
          length == MemoryLayout.size(ofValue: peerPID), peerPID == parentPID else { _exit(78) }
    return fd
}

@MainActor
private final class RelayDelegate: NSObject, NSApplicationDelegate {
    let socket: Int32

    init(socket: Int32) {
        self.socket = socket
    }

    func applicationDidFinishLaunching(_: Notification) {
        // Remote registration alone keeps challenge pushes out of notification history.
        NSApplication.shared.registerForRemoteNotifications()
    }

    func application(_: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        guard !token.isEmpty, token.count <= 128 else { return }
        send(.deviceToken(token.map { String(format: "%02x", $0) }.joined()))
    }

    func application(_: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        send(.registrationFailed(String(error.localizedDescription.prefix(512))))
    }

    func application(_: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: userInfo), data.count <= 16_384 else { return }
        send(.remoteNotification(data))
    }

    private func send(_ message: Message) {
        guard var frame = try? JSONEncoder().encode(message), frame.count <= 32_768 else { return }
        frame.append(10)
        frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(socket, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { _exit(0) }
                offset += count
            }
        }
    }
}

signal(SIGTERM, SIG_DFL)
signal(SIGINT, SIG_DFL)
guard let path = ProcessInfo.processInfo.environment["DARKBLOOM_APNS_RELAY_SOCKET"] else { _exit(78) }
let fd = connectToProvider(path)
// The provider sends no bytes. A readable socket means EOF or a protocol violation.
let providerExit = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
providerExit.setEventHandler { _exit(0) }
providerExit.resume()
let app = NSApplication.shared
private let delegate = RelayDelegate(socket: fd)
app.delegate = delegate
app.setActivationPolicy(.accessory)
withExtendedLifetime((delegate, providerExit)) { app.run() }
#endif
