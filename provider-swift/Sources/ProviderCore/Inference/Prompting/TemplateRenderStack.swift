import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The stack a chat template renders on. A request renders its prompt on its caller's thread, a Swift concurrency
/// cooperative thread with a 512 KiB stack, and a template that formats a tool schema with a recursive macro
/// (Gemma 4's `format_parameters`, GPT-OSS's `render_typescript_type`) recurses in the Jinja interpreter once per
/// schema level. Measured with swift-jinja 2.3.6, the 64 levels a request may nest (`JSONNestingLimit`) need up to
/// 3 MiB of stack in a release build and up to 8 MiB in a debug build with GPT-OSS's template (Gemma 4's needs about
/// half), more than that thread has.
///
/// Renders run on a small persistent pool of pre-allocated `bytes`-stack worker threads while the caller waits,
/// avoiding per-request `mmap`/`pthread_create`/`munmap` TLB shootdowns. Each worker temporarily adopts the caller's
/// QoS class for the duration of the job so request renders keep request priority and background self-checks stay in
/// the background.
enum TemplateRenderStack {
    /// 16 MiB: twice what a debug build used for the deepest schema a request may carry, and five times a release
    /// build's.
    static let bytes = 16 << 20

    /// Maximum persistent 16 MiB worker threads kept alive in the pool.
    static let maxWorkers = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))

    /// `body`'s value, or its error, from a pooled worker thread with `bytes` of stack (or directly on the current
    /// thread if it already has at least `bytes` of stack, preventing re-entrant pool deadlock). `body` need not
    /// escape: the caller waits for the worker, which lets go of it before the caller goes on. The worker runs at its
    /// caller's quality of service. A worker inherits no task-local value; a render reads none (its filters and
    /// bindings arrive in the render context).
    static func run<Value, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        if Thread.current.stackSize >= bytes {
            return try body()
        }
        let result: Result<Value, Failure> = withoutActuallyEscaping(body) { body in
            let job = Job(body)
            let done = DispatchSemaphore(value: 0)
            let workItem: WorkItem
            #if canImport(Darwin)
            workItem = WorkItem(qosClass: qos_class_self()) {
                job.run()
                done.signal()
            }
            #else
            workItem = WorkItem {
                job.run()
                done.signal()
            }
            #endif
            WorkerPool.shared.enqueue(workItem)
            done.wait()
            return job.result!
        }
        return try result.get()
    }

    #if DEBUG
    /// Tests only: number of persistent worker threads currently spawned in the pool.
    static var spawnedWorkerCountForTesting: Int {
        WorkerPool.shared.spawnedWorkerCount
    }
    #endif

    private struct WorkItem: @unchecked Sendable {
        #if canImport(Darwin)
        let qosClass: qos_class_t
        #endif
        let execute: () -> Void
    }

    /// Persistent bounded pool of `bytes`-stack OS threads backed by an `NSCondition` FIFO queue.
    /// Workers are created lazily on demand up to `TemplateRenderStack.maxWorkers` and then reused
    /// across requests for the lifetime of the process.
    private final class WorkerPool: @unchecked Sendable {
        static let shared = WorkerPool()

        private let condition = NSCondition()
        private var queue: [WorkItem] = []
        private var head = 0
        private var workerCount = 0
        private var idleWorkers = 0

        var spawnedWorkerCount: Int {
            condition.lock()
            defer { condition.unlock() }
            return workerCount
        }

        func enqueue(_ item: WorkItem) {
            condition.lock()
            queue.append(item)
            let pending = queue.count - head
            let shouldSpawn = pending > idleWorkers && workerCount < TemplateRenderStack.maxWorkers
            var spawnIndex = 0
            if shouldSpawn {
                spawnIndex = workerCount
                workerCount += 1
            }
            if idleWorkers > 0 {
                condition.signal()
            }
            condition.unlock()

            if shouldSpawn {
                spawnWorker(index: spawnIndex)
            }
        }

        private func spawnWorker(index: Int) {
            let thread = Thread { [weak self] in
                self?.workerLoop()
            }
            thread.name = "darkbloom.template-render.\(index)"
            thread.stackSize = TemplateRenderStack.bytes
            thread.qualityOfService = .default
            thread.start()
        }

        private func workerLoop() {
            while true {
                condition.lock()
                idleWorkers += 1
                while head >= queue.count {
                    condition.wait()
                }
                idleWorkers -= 1
                let item = queue[head]
                head += 1
                if head >= queue.count {
                    queue.removeAll(keepingCapacity: true)
                    head = 0
                } else if head >= 32, head * 2 >= queue.count {
                    queue.removeFirst(head)
                    head = 0
                }
                condition.unlock()

                autoreleasepool {
                    #if canImport(Darwin)
                    let previousQoS = qos_class_self()
                    if previousQoS != item.qosClass {
                        pthread_set_qos_class_self_np(item.qosClass, 0)
                    }
                    defer {
                        if previousQoS != item.qosClass {
                            pthread_set_qos_class_self_np(previousQoS, 0)
                        }
                    }
                    #endif
                    item.execute()
                }
            }
        }
    }

    /// The render a worker runs, and its outcome: written once on that worker before it signals, read after.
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
