import Foundation

public enum ClusterSessionSnapshotError: Error, CustomStringConvertible, Equatable, Sendable {
    case tooLarge(Int)
    case notRegularFile
    case malformed
    case unsupportedSchema(Int)
    case invalidState([ClusterSessionViolation])
    case ioFailure(Int32)
    case writeFailed(Int32)

    public var description: String {
        switch self {
        case .tooLarge(let bytes): "session snapshot is \(bytes) bytes"
        case .notRegularFile: "session snapshot is not a regular file"
        case .malformed: "session snapshot is malformed"
        case .unsupportedSchema(let version): "session snapshot schema \(version) is unsupported"
        case .invalidState(let violations): "session snapshot state is invalid: \(violations.map(\.rawValue).joined(separator: ","))"
        case .ioFailure(let code): "session snapshot read failed (\(code))"
        case .writeFailed(let code): "session snapshot write failed (\(code))"
        }
    }
}

public enum ClusterSessionSnapshotCodec {
    public static let maxBytes = 65_536

    public static func encode(
        _ state: ClusterSessionFsmState, policy: ClusterSessionPolicy = .default
    ) throws -> Data {
        let violations = ClusterSessionFsm.validate(state, policy: policy)
        guard violations.isEmpty else { throw ClusterSessionSnapshotError.invalidState(violations) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do { data = try encoder.encode(state) } catch { throw ClusterSessionSnapshotError.malformed }
        guard data.count <= maxBytes else { throw ClusterSessionSnapshotError.tooLarge(data.count) }
        return data
    }

    public static func decode(
        _ data: Data, policy: ClusterSessionPolicy = .default
    ) throws -> ClusterSessionFsmState {
        guard !data.isEmpty, data.count <= maxBytes else { throw ClusterSessionSnapshotError.tooLarge(data.count) }
        let state: ClusterSessionFsmState
        do { state = try JSONDecoder().decode(ClusterSessionFsmState.self, from: data) } catch {
            throw ClusterSessionSnapshotError.malformed
        }
        guard state.schemaVersion == ClusterSessionFsmState.schemaVersion else {
            throw ClusterSessionSnapshotError.unsupportedSchema(state.schemaVersion)
        }
        let violations = ClusterSessionFsm.validate(state, policy: policy)
        guard violations.isEmpty else { throw ClusterSessionSnapshotError.invalidState(violations) }
        return state
    }
}

public protocol ClusterSessionSnapshotPersisting: Sendable {
    func save(_ state: ClusterSessionFsmState) throws
    func load() throws -> ClusterSessionFsmState?
}

public struct ClusterSessionSnapshotStore: ClusterSessionSnapshotPersisting, Sendable {
    public let fileURL: URL
    public let policy: ClusterSessionPolicy

    public init(fileURL: URL, policy: ClusterSessionPolicy = .default) {
        self.fileURL = fileURL
        self.policy = policy
    }

    public func load() throws -> ClusterSessionFsmState? {
        guard fileURL.isFileURL, fileURL.path.hasPrefix("/") else { throw ClusterSessionSnapshotError.ioFailure(EINVAL) }
        let descriptor = fileURL.path.withCString { open($0, O_RDONLY | O_NOFOLLOW) }
        if descriptor < 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw ClusterSessionSnapshotError.ioFailure(code)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw ClusterSessionSnapshotError.ioFailure(errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ClusterSessionSnapshotError.notRegularFile }
        guard info.st_size > 0, info.st_size <= off_t(ClusterSessionSnapshotCodec.maxBytes) else {
            throw ClusterSessionSnapshotError.tooLarge(Int(info.st_size))
        }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer -> Int in
                read(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw ClusterSessionSnapshotError.ioFailure(errno)
            }
            if count == 0 { throw ClusterSessionSnapshotError.malformed }
            offset += count
        }
        return try ClusterSessionSnapshotCodec.decode(Data(bytes), policy: policy)
    }

    public func save(_ state: ClusterSessionFsmState) throws {
        guard fileURL.isFileURL, fileURL.path.hasPrefix("/") else { throw ClusterSessionSnapshotError.writeFailed(EINVAL) }
        let data = try ClusterSessionSnapshotCodec.encode(state, policy: policy)
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ClusterSessionSnapshotError.writeFailed(EIO)
        }
        let temporary = directory.appendingPathComponent(
            ".session-fsm-\(getpid())-\(UUID().uuidString.lowercased()).tmp"
        )
        let descriptor = temporary.path.withCString {
            open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        guard descriptor >= 0 else { throw ClusterSessionSnapshotError.writeFailed(errno) }
        var descriptorOpen = true
        var committed = false
        defer {
            if descriptorOpen { close(descriptor) }
            if !committed { _ = temporary.path.withCString { unlink($0) } }
        }
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { buffer -> Int in
                write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw ClusterSessionSnapshotError.writeFailed(errno)
            }
            offset += count
        }
        guard fsync(descriptor) == 0 else { throw ClusterSessionSnapshotError.writeFailed(errno) }
        guard close(descriptor) == 0 else {
            descriptorOpen = false
            throw ClusterSessionSnapshotError.writeFailed(errno)
        }
        descriptorOpen = false
        guard rename(temporary.path, fileURL.path) == 0 else {
            throw ClusterSessionSnapshotError.writeFailed(errno)
        }
        committed = true
        let directoryDescriptor = directory.path.withCString { open($0, O_RDONLY) }
        guard directoryDescriptor >= 0 else { throw ClusterSessionSnapshotError.writeFailed(errno) }
        let syncResult = fsync(directoryDescriptor)
        let syncCode = errno
        close(directoryDescriptor)
        guard syncResult == 0 else { throw ClusterSessionSnapshotError.writeFailed(syncCode) }
    }
}
