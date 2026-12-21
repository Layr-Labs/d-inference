import Foundation
import zlib

/// The largest release archive the updater accepts.
///
/// A release archive is about 450 MB. The cap is far above that, so it never
/// stops a real release. It bounds what is ever written to disk, hashed or
/// handed to extraction (`SelfUpdater.downloadAndVerify`):
///
/// - Before the download, an archive whose server declares a larger
///   `Content-Length` (in its answer to a HEAD request) is refused, so it is
///   never downloaded.
/// - The download itself stops, and its file is deleted, as soon as it would
///   write more than the cap (`download`), whatever length its server declares,
///   or none.
/// - After the download, the download's own declared length and the file's
///   size on disk are checked before the hash and before extraction; a file
///   whose size can't be read is refused.
enum UpdateArchiveLimit {
    static let maximumBytes: Int64 = 4 * 1024 * 1024 * 1024

    static let maximumReleaseMetadataBytes = 256 * 1024

    static func fetchReleaseMetadata(
        _ request: URLRequest, session: URLSession, delegate: (any URLSessionTaskDelegate)? = nil,
        maximumBytes: Int = maximumReleaseMetadataBytes
    ) async throws -> (data: Data, response: URLResponse) {
        guard maximumBytes >= 0 else { throw TooLarge(maximumBytes: Int64(maximumBytes)) }
        let task = session.dataTask(with: request)
        let reader = CappedReleaseMetadata(maximumBytes: maximumBytes, metricsDelegate: delegate)
        task.delegate = reader
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.attach(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// A download stopped because it would have written more than `maximumBytes`.
    struct TooLarge: Error, Equatable {
        let maximumBytes: Int64
    }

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

    /// Downloads `url` into a new temporary file, never writing more than `maximumBytes` to it. The body is written
    /// in the chunks the system delivers (`CappedArchiveWriter`), each counted before it is written: once the total
    /// would pass the cap, the download is cancelled, the file deleted, and `TooLarge` thrown. An answer other than
    /// 200 returns its response and no file, with nothing written.
    static func download(_ url: URL, session: URLSession, maximumBytes: Int64 = maximumBytes)
        async throws -> (file: URL?, response: URLResponse) {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-update-\(UUID().uuidString).download")
        let writer = CappedArchiveWriter(file: file, maximumBytes: maximumBytes)
        let task = session.dataTask(with: url)
        task.delegate = writer
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<CappedArchiveWriter.Download, Error>) in
                writer.attach(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

private final class CappedReleaseMetadata: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Metadata = (data: Data, response: URLResponse)

    private let maximumBytes: Int
    private let metricsDelegate: (any URLSessionTaskDelegate)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Metadata, Error>?
    private var result: Result<Metadata, Error>?
    private var bytes = Data()
    private var exceeded = false

    init(maximumBytes: Int, metricsDelegate: (any URLSessionTaskDelegate)?) {
        self.maximumBytes = maximumBytes
        self.metricsDelegate = metricsDelegate
    }

    func attach(_ continuation: CheckedContinuation<Metadata, Error>) {
        // Cancellation can finish a suspended URLSession task before attach runs.
        let completed = lock.withLock {
            if result == nil { self.continuation = continuation }
            return result
        }
        if let completed { continuation.resume(with: completed) }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let refuse = lock.withLock {
            exceeded = exceeded || response.expectedContentLength > Int64(maximumBytes)
            return exceeded
        }
        completionHandler(refuse ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let cancel = lock.withLock {
            guard result == nil, !exceeded else { return false }
            guard data.count <= maximumBytes - bytes.count else {
                exceeded = true
                return true
            }
            bytes.append(data)
            return false
        }
        if cancel { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        metricsDelegate?.urlSession?(session, task: task, didFinishCollecting: metrics)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (waiting, completion) = lock.withLock {
            let completion: Result<Metadata, Error>
            if exceeded {
                completion = .failure(UpdateArchiveLimit.TooLarge(maximumBytes: Int64(maximumBytes)))
            } else if let error {
                completion = .failure(error)
            } else if let response = task.response {
                completion = .success((bytes, response))
            } else {
                completion = .failure(URLError(.badServerResponse))
            }
            result = completion
            let waiting = continuation
            continuation = nil
            return (waiting, completion)
        }
        waiting?.resume(with: completion)
    }
}

/// Writes one `UpdateArchiveLimit.download` to its file as the chunks arrive, in the data-delegate form
/// `StreamingFileDownloadDelegate` uses for model shards: `URLSession.AsyncBytes` hands over one byte per step, far too
/// slow for a ≈450 MB archive. URLSession calls the delegate one callback at a time and delivers the next chunk only
/// after the last one is written, so the socket is held to the disk's pace and nothing more than a chunk is in memory.
///
/// Each chunk is counted before it is written; one that would take the total past the cap is not written, and the
/// download is cancelled. Every end but a whole 200 answer deletes the file; an answer other than 200 has none.
private final class CappedArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Download = (file: URL?, response: URLResponse)

    private let file: URL
    private let maximumBytes: Int64

    // Mutated only from the URLSession delegate queue (callbacks are serialized).
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var refused: URLResponse?
    private var stopped: Error?

    // Cancellation can complete the task before `attach` runs: the first result is kept, so either order resumes the
    // waiter exactly once.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Download, Error>?
    private var result: Result<Download, Error>?

    init(file: URL, maximumBytes: Int64) {
        self.file = file
        self.maximumBytes = maximumBytes
        super.init()
    }

    /// Attaches the awaiting continuation. Call exactly once, immediately before `task.resume()`.
    func attach(_ continuation: CheckedContinuation<Download, Error>) {
        let completed: Result<Download, Error>? = lock.withLock {
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let completed { continuation.resume(with: completed) }
    }

    private func finish(_ result: Result<Download, Error>) {
        let waiting: CheckedContinuation<Download, Error>? = lock.withLock {
            guard self.result == nil else { return nil }
            self.result = result
            let waiting = continuation
            continuation = nil
            return waiting
        }
        waiting?.resume(with: result)
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            refused = response
            completionHandler(.cancel)
            return
        }
        do {
            guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            handle = try FileHandle(forWritingTo: file)
        } catch {
            stopped = error
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard stopped == nil, let handle else { return }
        let (total, overflow) = received.addingReportingOverflow(Int64(data.count))
        guard !overflow, total <= maximumBytes else {
            stopped = UpdateArchiveLimit.TooLarge(maximumBytes: maximumBytes)
            dataTask.cancel()
            return
        }
        do {
            // A synchronous write is the backpressure: the next chunk isn't delivered until it returns.
            try handle.write(contentsOf: data)
            received = total
        } catch {
            stopped = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        let opened = handle != nil
        handle = nil
        // A stop or refusal decided while receiving wins over the cancellation error our own cancel produces.
        if let stopped {
            try? FileManager.default.removeItem(at: file)
            finish(.failure(stopped))
        } else if let refused {
            finish(.success((file: nil, response: refused)))
        } else if let error {
            try? FileManager.default.removeItem(at: file)
            finish(.failure(error))
        } else if opened, let response = task.response {
            finish(.success((file: file, response: response)))
        } else {
            try? FileManager.default.removeItem(at: file)
            finish(.failure(URLError(.badServerResponse)))
        }
    }
}

extension UpdateArchiveLimit {
    struct ExtractionBudget: Sendable, Equatable {
        var maximumExpandedBytes: Int64 = 4 * 1024 * 1024 * 1024
        var maximumEntries: Int = 10_000
        var minimumFreeDiskHeadroomBytes: Int64 = 1024 * 1024 * 1024

        static let `default` = Self()
    }

    enum ExtractionLimitError: Error, Equatable, CustomStringConvertible {
        case expandedSizeExceeded
        case entryCountExceeded
        case insufficientDiskHeadroom
        case malformedArchive(String)
        case unsafeEntry(String)

        var description: String {
            switch self {
            case .expandedSizeExceeded: "Release archive exceeds the expanded byte budget"
            case .entryCountExceeded: "Release archive exceeds the entry budget"
            case .insufficientDiskHeadroom: "Insufficient available disk space to extract the release"
            case .malformedArchive(let detail): "Malformed release archive: \(detail)"
            case .unsafeEntry(let detail): "Unsafe release archive entry: \(detail)"
            }
        }
    }

    static func inspectGzipTarArchive(
        at archiveURL: URL, budget: ExtractionBudget = .default
    ) throws -> (entries: Int, expandedBytes: Int64) {
        let (overhead, overheadOverflow) = Int64(budget.maximumEntries).multipliedReportingOverflow(by: 2048)
        let (payloadAndEntries, payloadOverflow) = budget.maximumExpandedBytes.addingReportingOverflow(overhead)
        let (maximumStreamBytes, streamOverflow) = payloadAndEntries.addingReportingOverflow(64 * 1024)
        guard budget.maximumExpandedBytes >= 0, budget.maximumEntries >= 0,
            !overheadOverflow, !payloadOverflow, !streamOverflow else {
            throw ExtractionLimitError.expandedSizeExceeded
        }

        let file = try FileHandle(forReadingFrom: archiveURL)
        defer { try? file.close() }
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ExtractionLimitError.malformedArchive("could not initialize gzip decoder")
        }
        defer { inflateEnd(&stream) }
        let chunkSize = 64 * 1024
        var output = [UInt8](repeating: 0, count: chunkSize)
        var remaining = maximumStreamBytes
        var tar = TarInspection(budget: budget)
        while let input = try file.read(upToCount: chunkSize), !input.isEmpty {
            let ended = try input.withUnsafeBytes { source in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(source.count)
                repeat {
                    let status: Int32 = output.withUnsafeMutableBufferPointer { destination in
                        stream.next_out = destination.baseAddress
                        stream.avail_out = uInt(chunkSize)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    let produced = chunkSize - Int(stream.avail_out)
                    guard produced <= remaining else { throw ExtractionLimitError.expandedSizeExceeded }
                    remaining -= Int64(produced)
                    try tar.consume(output.prefix(produced))
                    if status == Z_STREAM_END {
                        guard stream.avail_in == 0 else {
                            throw ExtractionLimitError.malformedArchive("trailing gzip data")
                        }
                        return true
                    }
                    if status == Z_BUF_ERROR, stream.avail_in == 0, produced == 0 { return false }
                    guard status == Z_OK else { throw ExtractionLimitError.malformedArchive("invalid gzip data") }
                } while stream.avail_in > 0 || stream.avail_out == 0
                return false
            }
            if ended {
                guard try file.read(upToCount: 1)?.isEmpty != false, tar.ended else {
                    throw ExtractionLimitError.malformedArchive("missing tar terminator or trailing gzip data")
                }
                return (tar.entries, tar.expandedBytes)
            }
        }
        throw ExtractionLimitError.malformedArchive("incomplete gzip stream")
    }

    static func checkDiskHeadroom(
        at directory: URL, requiredBytes: Int64, budget: ExtractionBudget = .default,
        availableBytesProvider: ((URL) -> Int64?)? = nil
    ) throws {
        let available: Int64?
        if let availableBytesProvider {
            available = availableBytesProvider(directory)
        } else {
            let values = try? directory.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
            ])
            available = values?.volumeAvailableCapacityForImportantUsage
                ?? values?.volumeAvailableCapacity.map(Int64.init)
        }
        let (required, overflow) = requiredBytes.addingReportingOverflow(budget.minimumFreeDiskHeadroomBytes)
        guard requiredBytes >= 0, budget.minimumFreeDiskHeadroomBytes >= 0, !overflow,
            let available, available >= required else { throw ExtractionLimitError.insufficientDiskHeadroom }
    }

    static func verifyExtractedTree(at root: URL, budget: ExtractionBudget = .default) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var walkError: (any Error)?
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [],
            errorHandler: { _, error in walkError = error; return false })
        else { throw ExtractionLimitError.malformedArchive("cannot read extracted directory") }
        var bytes: Int64 = 0
        var entries = 0
        for case let file as URL in files {
            guard entries < budget.maximumEntries else { throw ExtractionLimitError.entryCountExceeded }
            entries += 1
            let values = try file.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                files.skipDescendants()
            } else if values.isRegularFile == true, let size = values.fileSize, size >= 0 {
                guard Int64(size) <= budget.maximumExpandedBytes - bytes else {
                    throw ExtractionLimitError.expandedSizeExceeded
                }
                bytes += Int64(size)
            } else if values.isDirectory != true {
                throw ExtractionLimitError.unsafeEntry(file.lastPathComponent)
            }
        }
        if let walkError { throw walkError }
    }
}

/// Reads tar framing incrementally. Only the current header or a bounded extension record is retained.
private struct TarInspection {
    private typealias Failure = UpdateArchiveLimit.ExtractionLimitError

    private enum ExtensionType: Equatable {
        case gnuLongLink, gnuLongName, paxGlobal, paxLocal
    }

    private enum EntryType: Equatable {
        case file, hardLink, symbolicLink, directory
        case extensionRecord(ExtensionType)

        init?(_ flag: UInt8) {
            switch flag {
            case 0, UInt8(ascii: "0"): self = .file
            case UInt8(ascii: "1"): self = .hardLink
            case UInt8(ascii: "2"): self = .symbolicLink
            case UInt8(ascii: "5"): self = .directory
            case UInt8(ascii: "K"): self = .extensionRecord(.gnuLongLink)
            case UInt8(ascii: "L"): self = .extensionRecord(.gnuLongName)
            case UInt8(ascii: "g"): self = .extensionRecord(.paxGlobal)
            case UInt8(ascii: "x"): self = .extensionRecord(.paxLocal)
            default: return nil
            }
        }
    }

    private static let blockBytes = 512
    private static let maximumExtensionBytes = 1024 * 1024
    let budget: UpdateArchiveLimit.ExtractionBudget
    private(set) var entries = 0
    private(set) var expandedBytes: Int64 = 0
    private var header: [UInt8] = []
    private var extensionBytes: [UInt8] = []
    private var extensionType: ExtensionType?
    private var payloadRemaining: Int64 = 0
    private var paddingRemaining = 0
    private var zeroBlocks = 0
    private var global: [String: String] = [:]
    private var local: [String: String] = [:]
    private var longName: String?
    private var longLink: String?
    private var pendingExtension = false

    var ended: Bool { zeroBlocks == 2 }

    mutating func consume(_ bytes: ArraySlice<UInt8>) throws {
        var cursor = bytes.startIndex
        while cursor < bytes.endIndex {
            let remaining = bytes.endIndex - cursor
            if ended {
                guard bytes[cursor...].allSatisfy({ $0 == 0 }) else {
                    throw Failure.malformedArchive("nonzero bytes after the tar terminator")
                }
                return
            }
            if payloadRemaining > 0 {
                let count = Int(min(payloadRemaining, Int64(remaining)))
                if extensionType != nil { extensionBytes.append(contentsOf: bytes[cursor..<(cursor + count)]) }
                payloadRemaining -= Int64(count)
                cursor += count
                if payloadRemaining == 0 { try finishExtension() }
            } else if paddingRemaining > 0 {
                let count = min(paddingRemaining, remaining)
                paddingRemaining -= count
                cursor += count
            } else {
                let count = min(Self.blockBytes - header.count, remaining)
                header.append(contentsOf: bytes[cursor..<(cursor + count)])
                cursor += count
                if header.count == Self.blockBytes {
                    try acceptHeader()
                    header.removeAll(keepingCapacity: true)
                }
            }
        }
    }

    private mutating func acceptHeader() throws {
        if header.allSatisfy({ $0 == 0 }) {
            guard !pendingExtension else { throw Failure.malformedArchive("extension without an entry") }
            zeroBlocks += 1
            return
        }
        guard zeroBlocks == 0,
            let checksum = Self.number(header[148..<156]),
            checksum == header.enumerated().reduce(Int64(0), {
                $0 + Int64((148..<156).contains($1.offset) ? 32 : $1.element)
            }),
            let rawSize = Self.number(header[124..<136])
        else { throw Failure.malformedArchive("invalid tar header") }
        let name = try Self.string(header[0..<100])
        // POSIX ustar uses this field for the prefix; GNU tar reuses it for other fields.
        let prefix = header[257..<263].elementsEqual([117, 115, 116, 97, 114, 0])
            ? try Self.string(header[345..<500]) : ""
        let path = prefix.isEmpty ? name : prefix + "/" + name
        if !path.isEmpty { try Self.requireSafePath(path) }
        guard let type = EntryType(header[156]) else { throw Failure.unsafeEntry(path) }
        var size = rawSize
        switch type {
        case .extensionRecord(let extensionKind):
            guard size > 0, size <= Self.maximumExtensionBytes else {
                throw Failure.malformedArchive("invalid tar extension length")
            }
            pendingExtension = true
            extensionType = extensionKind
        case .file, .directory, .symbolicLink, .hardLink:
            guard entries < budget.maximumEntries else { throw Failure.entryCountExceeded }
            entries += 1
            let effective = global.merging(local) { _, local in local }
            if let value = effective["size"] {
                guard let parsed = Self.decimal(value.utf8) else { throw Failure.malformedArchive("invalid PAX size") }
                size = parsed
            }
            let resolvedPath = longName ?? effective["path"] ?? path
            try Self.requireSafePath(resolvedPath)
            if type == .symbolicLink || type == .hardLink {
                let inlineTarget = try Self.string(header[157..<257])
                let linkTarget = longLink ?? effective["linkpath"] ?? inlineTarget
                try Self.requireSafePath(linkTarget)
                if !inlineTarget.isEmpty { try Self.requireSafePath(inlineTarget) }
            }
            guard type == .file || size == 0 else {
                throw Failure.malformedArchive("non-file entry carries a payload")
            }
            guard size <= budget.maximumExpandedBytes - expandedBytes else { throw Failure.expandedSizeExceeded }
            expandedBytes += size
            pendingExtension = false
            local.removeAll()
            longName = nil
            longLink = nil
        }
        payloadRemaining = size
        let blockSize = Int64(Self.blockBytes)
        paddingRemaining = Int((blockSize - size % blockSize) % blockSize)
    }

    private mutating func finishExtension() throws {
        guard let extensionType else { return }
        switch extensionType {
        case .gnuLongName, .gnuLongLink:
            let name = try Self.string(extensionBytes[...])
            try Self.requireSafePath(name)
            if extensionType == .gnuLongName { longName = name } else { longLink = name }
        case .paxGlobal, .paxLocal:
            let values = try Self.paxRecords(extensionBytes)
            if extensionType == .paxGlobal {
                for (key, value) in values { global[key] = value.isEmpty ? nil : value }
            } else {
                local.merge(values) { _, value in value }
            }
        }
        self.extensionType = nil
        extensionBytes.removeAll(keepingCapacity: true)
    }

    private static func paxRecords(_ bytes: [UInt8]) throws -> [String: String] {
        var records: [String: String] = [:]
        var start = 0
        while start < bytes.count {
            guard let space = bytes[start...].firstIndex(of: 32),
                let length = decimal(bytes[start..<space]), length <= bytes.count - start,
                length > space - start + 3 else { throw Failure.malformedArchive("invalid PAX record length") }
            let end = start + Int(length)
            guard bytes[end - 1] == 10,
                let equals = bytes[(space + 1)..<(end - 1)].firstIndex(of: 61),
                let key = String(bytes: bytes[(space + 1)..<equals], encoding: .utf8),
                !key.isEmpty, !key.utf8.contains(0) else {
                throw Failure.malformedArchive("invalid PAX record")
            }
            switch key {
            case "path", "linkpath", "size":
                guard let value = String(bytes: bytes[(equals + 1)..<(end - 1)], encoding: .utf8)
                else { throw Failure.malformedArchive("invalid PAX \(key)") }
                if !value.isEmpty {
                    if key == "size" {
                        guard decimal(value.utf8) != nil else { throw Failure.malformedArchive("invalid PAX size") }
                    } else {
                        try requireSafePath(value)
                    }
                }
                records[key] = value
            default:
                guard !key.hasPrefix("GNU.sparse"), key != "SCHILY.realsize", key != "SCHILY.filetype",
                    !key.hasPrefix("GNU.volume") else { throw Failure.unsafeEntry(key) }
            }
            start = end
        }
        return records
    }

    private static func requireSafePath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.utf8.contains(0),
            !path.split(separator: "/").contains("..") else { throw Failure.unsafeEntry(path) }
    }

    private static func string(_ bytes: ArraySlice<UInt8>) throws -> String {
        guard let value = String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) else {
            throw Failure.malformedArchive("invalid tar path")
        }
        return value
    }

    private static func decimal(_ bytes: some Collection<UInt8>) -> Int64? {
        guard !bytes.isEmpty, bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(String(decoding: bytes, as: UTF8.self))
    }

    private static func number(_ bytes: ArraySlice<UInt8>) -> Int64? {
        if let first = bytes.first, first & 0x80 != 0 {
            guard first & 0x40 == 0 else { return nil }
            var number = Int64(first & 0x3f)
            for byte in bytes.dropFirst() {
                guard number <= (Int64.max - Int64(byte)) / 256 else { return nil }
                number = number * 256 + Int64(byte)
            }
            return number
        }
        let octal = bytes.drop(while: { $0 == 32 }).prefix { $0 != 0 && $0 != 32 }
        guard !octal.isEmpty, octal.allSatisfy({ (48...55).contains($0) }),
            bytes.drop(while: { $0 == 32 }).dropFirst(octal.count).allSatisfy({ $0 == 0 || $0 == 32 })
        else { return nil }
        return Int64(String(decoding: octal, as: UTF8.self), radix: 8)
    }
}
