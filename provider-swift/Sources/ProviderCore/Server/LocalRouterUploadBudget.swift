import Foundation

/// The bytes of request bodies the local router has copied for URLSession and still holds. Each copy lives as long as
/// its upstream task, so a body is copied only once its size fits here: however many requests are passed on at once,
/// their copies stay within `capacity`.
final class LocalRouterUploadBudget: @unchecked Sendable {
    /// Twice the largest body the router collects (a chat completion's).
    static let standardCapacity = 2 * localInferenceMaxUploadBytes

    private let capacity: Int
    private let lock = NSLock()
    private var reserved = 0

    init(capacity: Int = standardCapacity) { self.capacity = capacity }

    /// Bytes reserved and not yet given back.
    var reservedBytes: Int { lock.withLock { reserved } }

    /// `bytes` of the budget, or nil when they don't fit beside what is already reserved.
    func reserve(_ bytes: Int) -> Reservation? {
        precondition(bytes >= 0, "a reservation is a size")
        let fits = lock.withLock {
            guard bytes <= capacity - reserved else { return false }
            reserved += bytes
            return true
        }
        return fits ? Reservation(budget: self, bytes: bytes) : nil
    }

    private func giveBack(_ bytes: Int) { lock.withLock { reserved -= bytes } }

    /// Reserved bytes, given back once: by `release()`, or when the reservation is let go.
    final class Reservation: @unchecked Sendable {
        let bytes: Int
        private let budget: LocalRouterUploadBudget
        private let lock = NSLock()
        private var released = false

        fileprivate init(budget: LocalRouterUploadBudget, bytes: Int) {
            self.budget = budget
            self.bytes = bytes
        }

        func release() {
            let first = lock.withLock {
                defer { released = true }
                return !released
            }
            if first { budget.giveBack(bytes) }
        }

        deinit { release() }
    }
}
