import Darwin
import Foundation

public enum APNsRelayMessage: Codable, Sendable, Equatable {
    case deviceToken(String)
    case registrationFailed(String)
    case remoteNotification(Data)

    fileprivate static let maximumFrameBytes = 32_768

    fileprivate func deliver(
        deviceToken: (String) -> Void,
        remoteNotification: ([String: Any]) -> Void
    ) throws {
        switch self {
        case .deviceToken(let token):
            guard !token.isEmpty, token.utf8.count <= 256, token.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { throw RelayError.invalidMessage }
            deviceToken(token)
        case .registrationFailed(let reason):
            guard reason.count <= 512 else { throw RelayError.invalidMessage }
        case .remoteNotification(let data):
            guard data.count <= 16_384,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw RelayError.invalidMessage
            }
            remoteNotification(object)
        }
    }
}

private enum RelayError: Error {
    case invalidPath, invalidPeer, invalidMessage, invalidState
}

private func unixAddress(_ path: String) throws -> sockaddr_un {
    var address = sockaddr_un()
    let bytes = path.utf8CString
    guard path.hasPrefix("/"), !path.utf8.contains(0), bytes.count <= 104 else { throw RelayError.invalidPath }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
    return address
}

private func socketCall(_ result: Int32) throws {
    guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func sameUser(_ fd: Int32) -> Bool {
    var credential = xucred()
    var length = socklen_t(MemoryLayout.size(ofValue: credential))
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &credential, &length) == 0
        && length == MemoryLayout.size(ofValue: credential) && credential.cr_uid == geteuid()
}

private func matchesPID(_ fd: Int32, expected: pid_t?) -> Bool {
    guard let expected else { return true }
    var pid: pid_t = 0
    var length = socklen_t(MemoryLayout.size(ofValue: pid))
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0
        && length == MemoryLayout.size(ofValue: pid) && pid == expected
}

/// The socket is listening at init so a spawned helper can connect immediately.
/// Only start reading after the expected child PID is set.
public final class APNsRelayServer: @unchecked Sendable {
    public let socketPath: String
    private let directory: String
    private let queue = DispatchQueue(label: "io.darkbloom.apns-relay")
    private let queueKey = DispatchSpecificKey<Bool>()
    private let pendingCloses = DispatchGroup()
    private let deviceToken: @Sendable (String) -> Void
    private let remoteNotification: @Sendable ([String: Any]) -> Void
    private let onUnavailable: (@Sendable () -> Void)?
    // The queue owns descriptors, sources, buffers and the unreaped child PID.
    private var listener: Int32
    private var listenerSource: DispatchSourceRead?
    private var connection: Int32 = -1
    private var connectionSource: DispatchSourceRead?
    private var childExitSource: DispatchSourceProcess?
    private var frame = Data()
    private var expectedPeerPID: pid_t?
    private var child: pid_t?
    private var unavailableReported = false

    public init(
        runDirectoryParent: String = "/tmp",
        expectedPeerPID: pid_t? = nil,
        deviceToken: @escaping @Sendable (String) -> Void,
        remoteNotification: @escaping @Sendable ([String: Any]) -> Void,
        onUnavailable: (@Sendable () -> Void)? = nil
    ) throws {
        var template = (runDirectoryParent + "/db-apns.XXXXXX").utf8CString
        let directory = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let directory else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let path = directory + "/s"
        do {
            try socketCall(chmod(directory, 0o700))
            var address = try unixAddress(path)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            try socketCall(fd)
            do {
                try socketCall(fcntl(fd, F_SETFD, FD_CLOEXEC))
                try socketCall(fcntl(fd, F_SETFL, O_NONBLOCK))
                try withUnsafePointer(to: &address) {
                    try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        try socketCall(bind(fd, $0, socklen_t(addressSize)))
                    }
                }
                try socketCall(chmod(path, 0o600))
                try socketCall(listen(fd, 4))
            } catch {
                close(fd)
                throw error
            }
            self.listener = fd
        } catch {
            unlink(path)
            rmdir(directory)
            throw error
        }
        self.directory = directory
        self.socketPath = path
        self.expectedPeerPID = expectedPeerPID
        self.deviceToken = deviceToken
        self.remoteNotification = remoteNotification
        self.onUnavailable = onUnavailable
        queue.setSpecific(key: queueKey, value: true)
    }

    public var isAvailable: Bool {
        if DispatchQueue.getSpecific(key: queueKey) == true { return listener >= 0 }
        return queue.sync { listener >= 0 }
    }

    public func start() throws {
        try queue.sync { try startReading() }
    }

    func launch(_ executable: String, environment: [String]) throws -> pid_t {
        try queue.sync {
            guard listener >= 0, listenerSource == nil, child == nil else { throw RelayError.invalidState }
            let pid = try APNsRelayHelperLauncher.spawn(executable, environment: environment)
            child = pid
            expectedPeerPID = pid
            do {
                try startReading()
            } catch {
                child = nil
                expectedPeerPID = nil
                APNsRelayHelperLauncher.terminateAndReap(pid)
                throw error
            }
            startChildExitObserver(for: pid)
            return pid
        }
    }

    private func startChildExitObserver(for pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        pendingCloses.enter()
        source.setCancelHandler { [pendingCloses] in pendingCloses.leave() }
        source.setRegistrationHandler { [weak self] in
            self?.handleChildExit(pid, blocking: false)
        }
        source.setEventHandler { [weak self] in
            self?.handleChildExit(pid, blocking: true)
        }
        childExitSource = source
        source.resume()
    }

    private func handleChildExit(_ pid: pid_t, blocking: Bool) {
        guard child == pid else { return }
        if blocking {
            APNsRelayHelperLauncher.reapExited(pid)
        } else {
            guard APNsRelayHelperLauncher.tryReap(pid) else { return }
        }
        child = nil
        while connection >= 0 && readFrames() {}
        tearDown(reportUnavailable: true)
    }

    private func startReading() throws {
        guard listener >= 0, listenerSource == nil else { throw RelayError.invalidState }
        let source = readSource(for: listener)
        source.setEventHandler { [weak self] in self?.acceptConnection() }
        listenerSource = source
        source.resume()
    }

    private func acceptConnection() {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        guard connection == -1, sameUser(fd), matchesPID(fd, expected: expectedPeerPID),
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            return
        }
        connection = fd
        let source = readSource(for: fd)
        source.setEventHandler { [weak self] in
            guard let self, self.connection == fd else { return }
            _ = self.readFrames()
        }
        connectionSource = source
        source.resume()
    }

    private func readSource(for fd: Int32) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        pendingCloses.enter()
        source.setCancelHandler { [pendingCloses] in
            close(fd)
            pendingCloses.leave()
        }
        return source
    }

    @discardableResult
    private func readFrames() -> Bool {
        var chunk = [UInt8](repeating: 0, count: 4096)
        let count = read(connection, &chunk, chunk.count)
        if count < 0, errno == EINTR || errno == EAGAIN { return false }
        guard count > 0 else { closeConnection(); return false }
        frame.append(contentsOf: chunk.prefix(count))
        do {
            while let newline = frame.firstIndex(of: 10) {
                let line = frame.prefix(upTo: newline)
                guard line.count <= APNsRelayMessage.maximumFrameBytes else { throw RelayError.invalidMessage }
                let message = try JSONDecoder().decode(APNsRelayMessage.self, from: line)
                frame.removeFirst(line.count + 1)
                try message.deliver(deviceToken: deviceToken, remoteNotification: remoteNotification)
                guard connection >= 0 else { return false }
                if case .registrationFailed = message {
                    FileHandle.standardError.write(Data("APNs registration failed; provider running un-attested\n".utf8))
                }
            }
            if frame.count > APNsRelayMessage.maximumFrameBytes { throw RelayError.invalidMessage }
            return true
        } catch {
            closeConnection()
            return false
        }
    }

    private func closeConnection() {
        if connection >= 0 { shutdown(connection, SHUT_RDWR) }
        connectionSource?.cancel()
        connectionSource = nil
        connection = -1
        frame.removeAll()
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            tearDown(reportUnavailable: false)
            return
        }
        queue.sync { tearDown(reportUnavailable: false) }
        pendingCloses.wait()
    }

    deinit { tearDown(reportUnavailable: false) }

    private func tearDown(reportUnavailable: Bool) {
        if let childExitSource {
            childExitSource.cancel()
            self.childExitSource = nil
        }
        let hadListener = listener >= 0
        if hadListener {
            closeConnection()
            if let listenerSource {
                listenerSource.cancel()
                self.listenerSource = nil
            } else {
                close(listener)
            }
            listener = -1
            unlink(socketPath)
            rmdir(directory)
        }
        if let child {
            self.child = nil
            APNsRelayHelperLauncher.terminateAndReap(child)
        }
        if reportUnavailable && hadListener && !unavailableReported {
            unavailableReported = true
            onUnavailable?()
        }
    }
}

private let addressSize = MemoryLayout<sockaddr_un>.size

public final class APNsRelayClient {
    private let fd: Int32

    public init(socketPath path: String) throws {
        var address = try unixAddress(path)
        let url = URL(fileURLWithPath: path)
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try socketCall(directory)
        defer { close(directory) }
        var parent = stat()
        var socketFile = stat()
        guard fstat(directory, &parent) == 0, parent.st_uid == geteuid(), parent.st_mode & 0o777 == 0o700,
              fstatat(directory, url.lastPathComponent, &socketFile, AT_SYMLINK_NOFOLLOW) == 0,
              socketFile.st_uid == geteuid(), socketFile.st_mode & S_IFMT == S_IFSOCK,
              socketFile.st_mode & 0o777 == 0o600 else { throw RelayError.invalidPath }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try socketCall(fd)
        do {
            try socketCall(fcntl(fd, F_SETFD, FD_CLOEXEC))
            var enabled: Int32 = 1
            try socketCall(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)))
            try withUnsafePointer(to: &address) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    try socketCall(connect(fd, $0, socklen_t(addressSize)))
                }
            }
            guard sameUser(fd) else { throw RelayError.invalidPeer }
            self.fd = fd
        } catch {
            close(fd)
            throw error
        }
    }

    public func send(_ message: APNsRelayMessage) throws {
        try message.deliver(deviceToken: { _ in }, remoteNotification: { _ in })
        var frame = try JSONEncoder().encode(message)
        guard frame.count <= APNsRelayMessage.maximumFrameBytes else { throw RelayError.invalidMessage }
        frame.append(10)
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += count
            }
        }
    }

    deinit { close(fd) }
}

public enum APNsRelayHelperLauncher {
    /// The variable the helper reads its socket path from. Set only in the
    /// helper's allowlisted environment, never in a service plist.
    public static let socketEnvironmentKey = "DARKBLOOM_APNS_RELAY_SOCKET"

    public static func launch(for server: APNsRelayServer) throws -> pid_t? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let directory = executable.deletingLastPathComponent()
        let name = "darkbloom-apns-relay"
        let candidates = [
            directory.appendingPathComponent(name),
            directory.deletingLastPathComponent().appendingPathComponent("Helpers").appendingPathComponent(name),
        ]
        guard let helper = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            return nil
        }
        let current = ProcessInfo.processInfo.environment
        let environment = ["\(socketEnvironmentKey)=\(server.socketPath)", "PATH=/usr/bin:/bin"]
            + ["HOME", "USER", "TMPDIR"].compactMap { key in current[key].map { "\(key)=\($0)" } }
        return try server.launch(helper.path, environment: environment)
    }

    fileprivate static func spawn(_ path: String, environment: [String]) throws -> pid_t {
        func check(_ result: Int32) throws {
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        }
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))
        // Terminal Ctrl-C drains the provider. The relay keeps receiving pushes until stop().
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var signals = sigset_t()
        sigemptyset(&signals)
        try check(posix_spawnattr_setsigmask(&attributes, &signals))
        sigaddset(&signals, SIGTERM)
        sigaddset(&signals, SIGINT)
        try check(posix_spawnattr_setsigdefault(&attributes, &signals))

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            try check(posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0))
        }

        var argv = [strdup(path), nil]
        var envp = environment.map { strdup($0) } + [nil]
        defer { for entry in argv + envp { free(entry) } }
        guard argv[0] != nil, envp.dropLast().allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, path, &actions, &attributes, &argv, &envp))
        return pid
    }

    fileprivate static func tryReap(_ pid: pid_t) -> Bool {
        reap(pid, options: WNOHANG)
    }

    fileprivate static func reapExited(_ pid: pid_t) {
        _ = reap(pid, options: 0)
    }

    private static func reap(_ pid: pid_t, options: Int32) -> Bool {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, options)
            if result < 0, errno == EINTR { continue }
            if result == pid, status & 0x7f == 0x7f {
                // A traced child may report a stop before its terminal status.
                if options == 0 { continue }
                return false
            }
            return result != 0
        }
    }

    fileprivate static func terminateAndReap(_ pid: pid_t) {
        guard !tryReap(pid) else { return }
        kill(pid, SIGTERM)
        for _ in 0..<10 {
            usleep(10_000)
            guard !tryReap(pid) else { return }
        }
        kill(pid, SIGKILL)
        reapExited(pid)
    }
}
