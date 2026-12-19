import DarkbloomHardwareLoad
import Foundation

/// Runs the read-only SMC reads off the cooperative thread pool so a slow SMC
/// round trip cannot stall inference work.
final class FanTelemetryQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "darkbloom.hardware-telemetry.fans", qos: .utility)

    func read(_ reader: any FanTelemetryReadingProviding) async -> FanTelemetryReading? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: reader.readTelemetry()) }
        }
    }
}

public actor HardwareTelemetryRuntime {
    private let topology: HardwareTopology
    private let sample: @Sendable () async -> HardwareSample?
    private let fanReader: any FanTelemetryReadingProviding
    private let fanQueue = FanTelemetryQueue()

    public init(
        topology: HardwareTopology,
        sample: @escaping @Sendable () async -> HardwareSample?,
        fanReader: any FanTelemetryReadingProviding
    ) {
        self.topology = topology
        self.sample = sample
        self.fanReader = fanReader
    }

    public static func live(
        providerPID: @escaping @Sendable () -> Int32? = {
            Int32(ProcessInfo.processInfo.processIdentifier)
        }
    ) -> HardwareTelemetryRuntime {
        let topology = TopologyProbe.read()
        let monitor = HardwareLoadMonitor.live(providerPID: providerPID)
        return HardwareTelemetryRuntime(
            topology: topology,
            sample: { await monitor.currentSample(waitingUpTo: .milliseconds(1500)) },
            fanReader: ReadOnlySMCFanTelemetry())
    }

    public func prometheusMetrics() async -> String {
        async let currentSample = sample()
        async let fans = fanQueue.read(fanReader)
        let report = HardwareTelemetryReport(
            chipFamily: topology.chipFamilyLabel, sample: await currentSample, fans: await fans)
        return HardwareTelemetryPrometheusRenderer.render(report)
    }
}

public enum HardwareTelemetryObserver {
    /// nil while the switch is off: no topology read, monitor, sampler or SMC
    /// reader is constructed, so the parent `/metrics` path stays untouched.
    public static func liveMetricsProvider(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        providerPID: @escaping @Sendable () -> Int32? = {
            Int32(ProcessInfo.processInfo.processIdentifier)
        }
    ) -> (@Sendable () async -> String)? {
        guard HardwareTelemetrySwitch.isEnabled(environment: environment) else { return nil }
        let runtime = HardwareTelemetryRuntime.live(providerPID: providerPID)
        return { await runtime.prometheusMetrics() }
    }
}
