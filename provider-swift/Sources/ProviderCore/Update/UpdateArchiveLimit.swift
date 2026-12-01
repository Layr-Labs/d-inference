import Foundation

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
