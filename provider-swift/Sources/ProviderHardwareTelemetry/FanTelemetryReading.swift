import DarkbloomFanCore
import Foundation

/// Read-only fan and GPU-temperature readings for the hardware telemetry
/// surface. Every value comes from SMC reads; nothing here writes SMC keys.
public struct FanTelemetryReading: Sendable, Equatable {
    public struct Fan: Sendable, Equatable {
        public let index: Int
        public let actualRPM: Double
        public let minimumRPM: Double
        public let maximumRPM: Double
        public let targetRPM: Double
        public let mode: String

        public init(
            index: Int, actualRPM: Double, minimumRPM: Double, maximumRPM: Double,
            targetRPM: Double, mode: String
        ) {
            self.index = index
            self.actualRPM = actualRPM
            self.minimumRPM = minimumRPM
            self.maximumRPM = maximumRPM
            self.targetRPM = targetRPM
            self.mode = mode
        }
    }

    public struct Temperature: Sendable, Equatable {
        public let sensor: String
        public let celsius: Double

        public init(sensor: String, celsius: Double) {
            self.sensor = sensor
            self.celsius = celsius
        }
    }

    public let fans: [Fan]
    public let temperatures: [Temperature]

    public init(fans: [Fan], temperatures: [Temperature]) {
        self.fans = fans
        self.temperatures = temperatures
    }
}

extension FanTelemetryReading {
    init(fans: [FanReading]?, temperatures: [GPUTemperatureReading]?) {
        self.fans = (fans ?? []).map { reading in
            Fan(
                index: reading.capability.index,
                actualRPM: reading.actualRPM,
                minimumRPM: reading.minimumRPM,
                maximumRPM: reading.maximumRPM,
                targetRPM: reading.targetRPM,
                mode: Self.label(reading.mode))
        }
        self.temperatures = (temperatures ?? []).map {
            Temperature(sensor: $0.key.rawValue, celsius: $0.celsius)
        }
    }

    private static func label(_ mode: FanMode) -> String {
        switch mode {
        case .automatic: return "automatic"
        case .manual: return "manual"
        case .system: return "system"
        case .unknown: return "unknown"
        }
    }
}
