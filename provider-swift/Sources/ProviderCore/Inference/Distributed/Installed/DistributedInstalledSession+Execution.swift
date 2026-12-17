import Foundation
import MLXLMCommon

extension DistributedInstalledSession: DistributedDeadlineExecutionOwner {
    public func readiness() -> DistributedResidentReadiness? { (try? activeOwner())?.readiness() }
    public func setReadinessInvalidationHandler(_ handler: @escaping @Sendable () -> Void) { installInvalidationHandler(handler) }
    public func projectFirstToken(_ request: CBv2Request, admission: CBv2FirstTokenDeadlineAdmission) -> CBv2FirstTokenProjectedWork {
        (try? activeOwner())?.projectFirstToken(request, admission: admission) ?? .unbounded(reason: nil)
    }
    public func reserve(_ request: CBv2Request, identity: DistributedResidentIdentity,
                        profileID: String, capacityLimit: Int) throws -> any DistributedResidentRequestLease {
        try trackSessionLease {
            try activeOwner(forReservation: true).reserve(request, identity: identity, profileID: profileID, capacityLimit: capacityLimit)
        }
    }
    public func reserve(_ request: CBv2Request, identity: DistributedResidentIdentity, profileID: String,
                        capacityLimit: Int, deadlineContext: DistributedRequestDeadlineContext) throws -> any DistributedResidentRequestLease {
        try trackSessionLease {
            try activeOwner(forReservation: true).reserve(request, identity: identity, profileID: profileID,
                capacityLimit: capacityLimit, deadlineContext: deadlineContext)
        }
    }

    private func trackSessionLease(
        _ reserve: () throws -> any DistributedResidentRequestLease
    ) throws -> any DistributedResidentRequestLease {
        if let sessionFsm, !sessionFsm.canAdmit { throw DistributedEngineError.unavailable }
        let lease = try reserve()
        guard let sessionFsm else { return lease }
        guard sessionFsm.requestAdmitted(now: DispatchTime.now().uptimeNanoseconds) else {
            lease.cancel()
            throw DistributedEngineError.unavailable
        }
        return ClusterSessionTrackedRequestLease(lease: lease) { [weak sessionFsm] in
            sessionFsm?.requestFinished(now: DispatchTime.now().uptimeNanoseconds)
        }
    }
    public func shutdown() async { await waitForStop() }
}
