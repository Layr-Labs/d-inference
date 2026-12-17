import Foundation
import MLXLMCommon

/// Forwards one resident request lease and reports its retirement once, so the
/// opt-in session ledger sees admission and completion of every request.
final class ClusterSessionTrackedRequestLease: DistributedResidentRequestLease, @unchecked Sendable {
    private let lease: any DistributedResidentRequestLease
    private let onFinished: @Sendable () -> Void
    private let lock = NSLock()
    private var finished = false

    init(lease: any DistributedResidentRequestLease, onFinished: @escaping @Sendable () -> Void) {
        self.lease = lease
        self.onFinished = onFinished
    }

    var identity: DistributedResidentIdentity { lease.identity }
    var requestID: CBv2RequestID { lease.requestID }
    var reservedBytes: Int { lease.reservedBytes }
    var bytesInUse: Int { lease.bytesInUse }
    var route: DistributedRequestRouteNote? { lease.route }

    func start(emit: @escaping @Sendable (DistributedResidentEvent) -> Bool) throws {
        try lease.start(emit: emit)
    }

    func cancel() {
        lease.cancel()
    }

    func requestCleanStop() -> Bool {
        lease.requestCleanStop()
    }

    func waitUntilRetired() async {
        await lease.waitUntilRetired()
        finishOnce()
    }

    func releaseResources() {
        lease.releaseResources()
        finishOnce()
    }

    private func finishOnce() {
        let shouldFinish = lock.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        if shouldFinish { onFinished() }
    }
}
