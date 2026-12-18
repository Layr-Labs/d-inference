import Foundation

/// Refuses every redirect, so a call that carries a credential reaches only the URL it was built for: a waitlist call,
/// and a desktop account read.
final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
