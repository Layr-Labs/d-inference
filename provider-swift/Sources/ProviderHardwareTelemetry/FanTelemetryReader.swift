import DarkbloomFanCore
import Foundation

public protocol FanTelemetryReadingProviding: Sendable {
    func readTelemetry() -> FanTelemetryReading?
}

/// Read-only SMC fan telemetry: discovers the inventory once and keeps it,
/// backs off after a failure, and never invokes an SMC write.
public final class ReadOnlySMCFanTelemetry: FanTelemetryReadingProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let makeBackend: @Sendable () throws -> any SMCBackend
    private let brandString: String?
    private let failureBackoff: TimeInterval
    private let now: @Sendable () -> Date
    private var reader: FanHardwareReader?
    private var inventory: FanInventory?
    private var failedAt: Date?

    public init(
        makeBackend: @escaping @Sendable () throws -> any SMCBackend = { try AppleSMCBackend() },
        brandString: String? = nil,
        failureBackoff: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.makeBackend = makeBackend
        self.brandString = brandString
        self.failureBackoff = failureBackoff
        self.now = now
    }

    public func readTelemetry() -> FanTelemetryReading? {
        lock.withLock {
            if let failedAt, now().timeIntervalSince(failedAt) < failureBackoff { return nil }
            do {
                let reader = try self.reader ?? FanHardwareReader(backend: makeBackend())
                let inventory = try self.inventory ?? reader.discover(brandString: brandString)
                let fans = try? reader.fanReadings(in: inventory)
                let temperatures = try? reader.gpuTemperatures(in: inventory)
                guard fans != nil || temperatures != nil else {
                    self.reader = nil
                    self.inventory = nil
                    failedAt = now()
                    return nil
                }
                self.reader = reader
                self.inventory = inventory
                failedAt = nil
                return FanTelemetryReading(fans: fans, temperatures: temperatures)
            } catch {
                self.reader = nil
                self.inventory = nil
                failedAt = now()
                return nil
            }
        }
    }
}
