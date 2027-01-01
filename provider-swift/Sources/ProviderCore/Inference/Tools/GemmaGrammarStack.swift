import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The stack a Gemma tool grammar is built on. `GemmaByteNFABuilder` recurses once per property along a path: at its
/// limit (`maxPathProperties`) a release build used 365 KB of the 512 KiB a request's thread has, and a debug build
/// needs more than there is. So each grammar is built on a thread of its own with `bytes` of stack while the caller
/// waits. The workers of `TemplateRenderStack` would do too, but every model's prompts are rendered on those few, and
/// a large grammar would hold them up.
enum GemmaGrammarStack {
    /// 16 MiB, as for a template render and a cluster plan.
    static let bytes = 16 << 20

    /// `body`'s value, or its error, from a thread with `bytes` of stack and its caller's quality of service. `body`
    /// need not escape: the caller waits for the thread, which lets go of it before the caller goes on. A thread
    /// inherits no task-local value, so the one the builder reads (`GemmaGrammarText.override`, which only a test
    /// binds) is bound again there.
    static func run<Value, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        let result: Result<Value, Failure> = withoutActuallyEscaping(body) { body in
            let job = Job(body)
            let wideText = GemmaGrammarText.override
            let done = DispatchSemaphore(value: 0)
            #if canImport(Darwin)
            let qosClass = qos_class_self()
            #endif
            let thread = Thread {
                #if canImport(Darwin)
                pthread_set_qos_class_self_np(qosClass, 0)
                #endif
                GemmaGrammarText.$override.withValue(wideText) { job.run() }
                done.signal()
            }
            thread.name = "darkbloom.gemma-grammar"
            thread.stackSize = bytes
            thread.start()
            done.wait()
            return job.result!
        }
        return try result.get()
    }

    /// The build a thread runs, and its outcome: written once on that thread before it signals, read after.
    private final class Job<Value, Failure: Error>: @unchecked Sendable {
        private var body: (() throws(Failure) -> Value)?
        private(set) var result: Result<Value, Failure>?
        init(_ body: @escaping () throws(Failure) -> Value) { self.body = body }

        /// Runs the body once and lets go of it, so the caller's closure is not held once its call returns.
        func run() {
            guard let body else { return }
            self.body = nil
            result = Result { () throws(Failure) -> Value in try body() }
        }
    }
}
