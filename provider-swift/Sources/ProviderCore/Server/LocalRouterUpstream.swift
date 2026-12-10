import Foundation
import NIOCore
import NIOFoundationCompat

/// One request the router sends to the coordinator.
public struct LocalRouterUpstreamRequest: Sendable {
    public var url: URL
    public var method: String
    /// Every header sent; nothing of the client's is forwarded but its `Content-Type` and `Accept`.
    public var headers: [String: String]
    public var body: ByteBuffer?
    /// Until the request is on the wire (its body sent) for a request with a body, else until the response head.
    public var connectTimeout: Duration
    /// The longest time without a byte from the coordinator, the head included: `self` may queue for 120 s first.
    public var idleTimeout: Duration

    public init(url: URL, method: String, headers: [String: String], body: ByteBuffer?, connectTimeout: Duration,
                idleTimeout: Duration) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.connectTimeout = connectTimeout
        self.idleTimeout = idleTimeout
    }
}

/// The coordinator's answer: its head, then its body as it arrives.
public struct LocalRouterUpstreamResponse: Sendable {
    public var status: Int
    /// Lower-cased names.
    public var headers: [String: String]
    public var body: AsyncThrowingStream<ByteBuffer, Error>
    /// Stops the request at the coordinator.
    public var cancel: @Sendable () -> Void

    public init(status: Int, headers: [String: String], body: AsyncThrowingStream<ByteBuffer, Error>,
                cancel: @escaping @Sendable () -> Void = {}) {
        self.status = status
        self.headers = headers
        self.body = body
        self.cancel = cancel
    }
}

public enum LocalRouterUpstreamError: Error, Equatable, CustomStringConvertible {
    case connectTimedOut
    case unreachable(String)
    /// More of an answer than the transport holds waited for its reader (a client that stopped reading); the request
    /// was stopped at the coordinator.
    case readerFellBehind
    /// The request bodies this Mac is already passing on fill `LocalRouterUploadBudget`; nothing was sent.
    case uploadBudgetExhausted

    public var description: String {
        switch self {
        case .connectTimedOut: return "Darkbloom did not answer the connection in time"
        case .unreachable(let reason): return reason
        case .readerFellBehind: return "the answer's reader fell too far behind Darkbloom"
        case .uploadBudgetExhausted: return "this Mac is already passing on as much request data as it holds at once"
        }
    }
}

/// How the router reaches the coordinator. Tests substitute a stub; the product uses `URLSessionLocalRouterTransport`.
public protocol LocalRouterTransport: Sendable {
    /// Returns once the response head arrives. Cancelling the calling task, letting go of the body before its end, or
    /// calling the answer's `cancel` cancels the request.
    func send(_ request: LocalRouterUpstreamRequest) async throws -> LocalRouterUpstreamResponse
}

/// The product transport: one ephemeral `URLSession` (no cookies, no cache, no credential storage), created with the
/// router's first upstream request. Body chunks are handed on as they arrive, so a streamed answer is never held back.
public final class URLSessionLocalRouterTransport: LocalRouterTransport, @unchecked Sendable {
    /// The most of an answer held for a reader that fell behind the coordinator (the relay waiting on a client that
    /// stopped reading). It bounds what waits unread, not an answer: a reader that keeps up is handed any size.
    /// URLSession pushes each chunk as it arrives on one delegate queue that serves every request, so nothing there
    /// waits for a reader: past this, the request is stopped instead (`UpstreamTaskHandler`).
    static let backlogCeiling = 32 * 1024 * 1024

    private let session: URLSession
    private let uploadBudget: LocalRouterUploadBudget

    public convenience init() { self.init(uploadBudget: LocalRouterUploadBudget()) }

    init(uploadBudget: LocalRouterUploadBudget) {
        self.uploadBudget = uploadBudget
        session = CoordinatorURLSession.make(Self.sessionConfiguration())
    }

    /// The session's configuration: nothing kept (cookies, cache, credentials), no waiting for connectivity, no total
    /// cap on a stream, and up to 64 connections to the coordinator.
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        // HTTP/2 multiplexes. A plain-HTTP coordinator (HTTP/1.1, the V0 harness through a tunnel) takes one request
        // per connection, and URLSession's default of 6 would hold a 7th concurrent pass-on until the connect
        // watchdog fails it.
        configuration.httpMaximumConnectionsPerHost = 64
        // No total cap: a stream ends when the coordinator ends it. The idle limit is per request.
        configuration.timeoutIntervalForResource = 7 * 24 * 3600
        return configuration
    }

    deinit { session.invalidateAndCancel() }

    public func send(_ request: LocalRouterUpstreamRequest) async throws -> LocalRouterUpstreamResponse {
        // The body's copy for URLSession lives as long as its task: its bytes are reserved before it is made, and
        // returned when the task ends (`UpstreamTaskHandler`).
        let upload = try request.body.map { body in
            guard let reservation = uploadBudget.reserve(body.readableBytes) else {
                throw LocalRouterUpstreamError.uploadBudgetExhausted
            }
            return reservation
        }
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = Self.seconds(request.idleTimeout)
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if let body = request.body { urlRequest.httpBody = Data(buffer: body) }

        let handler = UpstreamTaskHandler(upload: upload)
        let task = session.dataTask(with: urlRequest)
        task.delegate = handler
        handler.task = task
        let hasBody = request.body.map { $0.readableBytes > 0 } ?? false
        let connectTimeout = request.connectTimeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                handler.awaitHead(continuation)
                task.resume()
                // URLSession has no connect timeout of its own, and its idle timer must allow `self`'s queueing.
                // A request whose body has not left this Mac by then never reached the coordinator.
                Task { [weak task, weak handler] in
                    try? await Task.sleep(for: connectTimeout)
                    guard let task, let handler, !handler.receivedHead,
                          !hasBody || task.countOfBytesSent == 0 else { return }
                    handler.fail(LocalRouterUpstreamError.connectTimedOut)
                    task.cancel()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}

/// One upstream request's delegate: resumes the head once, then yields each body chunk as URLSession delivers it. It
/// never waits for the body's reader: it counts what the reader hasn't taken, and past
/// `URLSessionLocalRouterTransport.backlogCeiling` stops the request and ends the body with `readerFellBehind`.
final class UpstreamTaskHandler: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Head = Result<LocalRouterUpstreamResponse, Error>

    private let lock = NSLock()
    weak var task: URLSessionDataTask?
    private var _head: CheckedContinuation<LocalRouterUpstreamResponse, Error>?
    /// The head's outcome when it came before `awaitHead` (a request cancelled before it started ends at once),
    /// kept for that registration.
    private var settledHead: Head?
    private var _receivedHead = false
    private var failure: Error?
    /// The request body's share of `LocalRouterUploadBudget`, returned when the task ends.
    private var upload: LocalRouterUploadBudget.Reservation?
    /// Handed out once, with the head: the handler keeps only the continuation, so the relay letting go of the stream
    /// ends it (`onTermination`) and with it the request.
    private var body: AsyncThrowingStream<ByteBuffer, Error>?
    private let continuation: AsyncThrowingStream<ByteBuffer, Error>.Continuation
    /// Bytes yielded that the reader hasn't taken.
    private var backlog = 0
    private var fellBehind = false

    var receivedHead: Bool { lock.withLock { _receivedHead } }

    init(upload: LocalRouterUploadBudget.Reservation? = nil) {
        let (body, continuation) = AsyncThrowingStream<ByteBuffer, Error>.makeStream()
        self.body = body
        self.continuation = continuation
        self.upload = upload
        super.init()
        continuation.onTermination = { [weak self] termination in
            // The relay stopped reading (the client left): stop the upstream request too.
            if case .cancelled = termination { self?.task?.cancel() }
        }
    }

    /// Registers the caller waiting for the head. A head that already came, or a request that already ended, resumes
    /// it at once.
    func awaitHead(_ continuation: CheckedContinuation<LocalRouterUpstreamResponse, Error>) {
        let settled: Head? = lock.withLock {
            guard let settled = settledHead else {
                _head = continuation
                return nil
            }
            settledHead = nil
            return settled
        }
        if let settled { continuation.resume(with: settled) }
    }

    /// Caller holds `lock`. Settles the head, once: returns the waiting continuation to resume with `head`, or keeps
    /// `head` for `awaitHead` when none waits yet.
    private func settle(_ head: Head) -> CheckedContinuation<LocalRouterUpstreamResponse, Error>? {
        guard !_receivedHead else { return nil }
        _receivedHead = true
        guard let pending = _head else {
            settledHead = head
            return nil
        }
        _head = nil
        return pending
    }

    /// Fails the head (a connect timeout), keeping that reason over the cancellation that follows.
    func fail(_ error: Error) {
        let pending: CheckedContinuation<LocalRouterUpstreamResponse, Error>? = lock.withLock {
            guard !_receivedHead else { return nil }
            failure = error
            return settle(.failure(error))
        }
        pending?.resume(throwing: error)
        continuation.finish(throwing: error)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        let resumption: (CheckedContinuation<LocalRouterUpstreamResponse, Error>, LocalRouterUpstreamResponse)? =
            lock.withLock {
                guard !_receivedHead, let body = self.body else { return nil }
                self.body = nil
                let head = LocalRouterUpstreamResponse(
                    status: http.statusCode, headers: headers, body: pulled(body),
                    cancel: { [weak dataTask] in dataTask?.cancel() })
                return settle(.success(head)).map { ($0, head) }
            }
        completionHandler(.allow)
        if case let (pending, head)? = resumption { pending.resume(returning: head) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // nil: the request was already stopped, and these are URLSession's last chunks.
        let handOn: Bool? = lock.withLock {
            guard !fellBehind else { return nil }
            backlog += data.count
            fellBehind = backlog > URLSessionLocalRouterTransport.backlogCeiling
            return !fellBehind
        }
        switch handOn {
        case true?:
            continuation.yield(ByteBuffer(data: data))
        case false?:
            continuation.finish(throwing: LocalRouterUpstreamError.readerFellBehind)
            dataTask.cancel()
        case nil:
            break
        }
    }

    /// `body` as its reader pulls it: a chunk leaves the backlog when taken. Once the request was stopped for falling
    /// behind, the next pull ends the body with that error, so the answer can't read as whole: what still waits (at
    /// most the ceiling) is never handed on, and is freed when the reader lets go of the body.
    private func pulled(_ body: AsyncThrowingStream<ByteBuffer, Error>) -> AsyncThrowingStream<ByteBuffer, Error> {
        let chunks = BodyChunks(body)
        return AsyncThrowingStream(unfolding: { [self] in
            if lock.withLock({ fellBehind }) { throw LocalRouterUpstreamError.readerFellBehind }
            guard let chunk = try await chunks.next() else { return nil }
            lock.withLock { backlog -= chunk.readableBytes }
            return chunk
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never follow: the account key must reach only the configured coordinator.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let completion = error.map(Self.plain)
        let (pending, reason, upload) = lock.withLock {
            let reason = failure ?? completion
            defer { self.upload = nil }
            return (settle(.failure(reason ?? LocalRouterUpstreamError.unreachable("no answer"))), reason, self.upload)
        }
        // The task and its copy of the body are done with.
        upload?.release()
        if let pending { pending.resume(throwing: reason ?? LocalRouterUpstreamError.unreachable("no answer")) }
        if let reason { continuation.finish(throwing: reason) } else { continuation.finish() }
    }

    /// URLSession's error in plain words, without its user-info (which names the URL).
    private static func plain(_ error: Error) -> Error {
        if error is CancellationError { return error }
        let code = (error as? URLError)?.code
        switch code {
        case .cancelled?: return CancellationError()
        case .timedOut?: return LocalRouterUpstreamError.unreachable("Darkbloom stopped answering (timed out)")
        case .cannotFindHost?, .dnsLookupFailed?: return LocalRouterUpstreamError.unreachable("Darkbloom's address could not be found")
        case .cannotConnectToHost?: return LocalRouterUpstreamError.unreachable("Darkbloom refused the connection")
        case .notConnectedToInternet?: return LocalRouterUpstreamError.unreachable("this Mac is offline")
        case .networkConnectionLost?: return LocalRouterUpstreamError.unreachable("the connection to Darkbloom was lost")
        case .secureConnectionFailed?, .serverCertificateUntrusted?, .serverCertificateHasBadDate?,
             .serverCertificateNotYetValid?, .serverCertificateHasUnknownRoot?:
            return LocalRouterUpstreamError.unreachable("Darkbloom's secure connection failed")
        default:
            return LocalRouterUpstreamError.unreachable("Darkbloom could not be reached")
        }
    }
}

/// The raw body's one iterator, for its one reader, which pulls a chunk at a time (`AsyncThrowingStream.Iterator`
/// isn't Sendable).
private final class BodyChunks: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<ByteBuffer, Error>.Iterator

    init(_ body: AsyncThrowingStream<ByteBuffer, Error>) { iterator = body.makeAsyncIterator() }

    func next() async throws -> ByteBuffer? { try await iterator.next() }
}
