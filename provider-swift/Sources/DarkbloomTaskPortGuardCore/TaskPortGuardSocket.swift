import Darwin
import Foundation
import Security

/// The heartbeat channel: a UNIX-domain stream socket that the guard binds
/// and listens on itself, in a directory only root can write. No bootstrap
/// (Mach service) lookup is involved. Each side identifies the other from the
/// connection's own audit token (`LOCAL_PEERTOKEN`), which the kernel records
/// for the process that called `connect` or `listen`, so the guard must call
/// `listen` itself: a socket launchd created would name launchd.
public enum TaskPortGuardSocket {
    /// Creates the socket's directory (mode 0755), or accepts it only as a
    /// real directory that `owner` owns and no one else can write.
    public static func prepareDirectory(_ path: String, owner: uid_t = 0) throws {
        if mkdir(path, 0o755) != 0, errno != EEXIST { throw TaskPortGuardChannelError.socket("mkdir", errno) }
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else { throw TaskPortGuardChannelError.socket("lstat", errno) }
        guard metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_uid == owner,
              metadata.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            throw TaskPortGuardChannelError.socket("unsafe socket directory", EPERM)
        }
    }

    public static func listen(at path: String, backlog: Int32 = 8) throws -> Int32 {
        var address = try address(path)
        let descriptor = try stream()
        do {
            // Only a stale socket of the guard's own is replaced; anything else at the path stays and bind fails.
            var metadata = stat()
            if lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFSOCK { unlink(path) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw TaskPortGuardChannelError.socket("bind", errno) }
            // Any local user may connect; the guard answers only the signed provider (`TaskPortGuardPeer`).
            guard chmod(path, 0o666) == 0 else { throw TaskPortGuardChannelError.socket("chmod", errno) }
            guard Darwin.listen(descriptor, backlog) == 0 else { throw TaskPortGuardChannelError.socket("listen", errno) }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    public static func connect(to path: String) throws -> Int32 {
        var address = try address(path)
        let descriptor = try stream()
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            close(descriptor)
            throw TaskPortGuardChannelError.socket("connect", code)
        }
        return descriptor
    }

    /// Bounds each blocking `read` and `write` on `descriptor`.
    public static func setTimeouts(_ descriptor: Int32, seconds: TimeInterval) {
        var value = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &value, size)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &value, size)
    }

    public static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw TaskPortGuardChannelError.socket("write", errno) }
                offset += written
            }
        }
    }

    private static func stream() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw TaskPortGuardChannelError.socket("socket", errno) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        return descriptor
    }

    private static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw TaskPortGuardChannelError.socket("path too long", ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }
}

/// Who is on the other end of a heartbeat connection, from the kernel's
/// record of the connection rather than anything the peer sends.
public enum TaskPortGuardPeer {
    public static func auditToken(_ descriptor: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return token
    }

    public static func effectiveUID(_ descriptor: Int32) -> uid_t? {
        var uid = uid_t()
        var gid = gid_t()
        return getpeereid(descriptor, &uid, &gid) == 0 ? uid : nil
    }

    /// Whether the process `token` names is valid code satisfying `requirement`.
    public static func codeSatisfies(_ token: audit_token_t, requirement: String) -> Bool {
        var requirementRef: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &requirementRef) == errSecSuccess,
              let requirementRef else { return false }
        let tokenData = withUnsafeBytes(of: token) { Data($0) }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], requirementRef) == errSecSuccess
    }

    /// The process id in `token` (`audit_token_to_pid`).
    public static func pid(_ token: audit_token_t) -> pid_t {
        audit_token_to_pid(token)
    }

    /// The guard, as the provider requires it: root, and signed as the guard.
    public static func isGuard(_ descriptor: Int32) -> Bool {
        guard effectiveUID(descriptor) == 0, let token = auditToken(descriptor) else { return false }
        return codeSatisfies(token, requirement: TaskPortGuardIdentity.helperRequirement)
    }

    /// The provider, as the guard requires it: signed as the provider.
    public static func isProvider(_ descriptor: Int32) -> Bool {
        guard let token = auditToken(descriptor) else { return false }
        return codeSatisfies(token, requirement: TaskPortGuardIdentity.providerRequirement)
    }
}
