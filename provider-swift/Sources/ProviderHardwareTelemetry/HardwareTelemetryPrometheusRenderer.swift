import DarkbloomHardwareLoad
import Foundation

/// One coherent hardware telemetry observation. Optional sources stay nil so
/// Prometheus lines are omitted rather than zero-filled.
public struct HardwareTelemetryReport: Sendable, Equatable {
    public var chipFamily: String
    public var sample: HardwareSample?
    public var fans: FanTelemetryReading?

    public init(chipFamily: String, sample: HardwareSample?, fans: FanTelemetryReading?) {
        self.chipFamily = chipFamily
        self.sample = sample
        self.fans = fans
    }
}

extension HardwareTopology {
    /// Low-cardinality chip family label (`m1`...`m5`, or `unknown`).
    public var chipFamilyLabel: String {
        let tokens = chip.uppercased().split { !$0.isLetter && !$0.isNumber }
        for family in ["M5", "M4", "M3", "M2", "M1"] where tokens.contains(Substring(family)) {
            return family.lowercased()
        }
        return "unknown"
    }
}

/// Renders provider-local hardware gauges as Prometheus text. All labels are
/// bounded: `chip_family`, fan index, sensor key and closed state enums; no
/// provider, account or model identifiers are ever labels.
public enum HardwareTelemetryPrometheusRenderer {
    public static func render(_ report: HardwareTelemetryReport) -> String {
        guard report.sample != nil || report.fans != nil else { return "" }
        var families: [String: [String]] = [:]
        let chip = escapeLabel(report.chipFamily)
        let chipLabel = "chip_family=\"\(chip)\""

        func add(_ name: String, _ labels: String, _ value: String) {
            families[name, default: []].append("\(name){\(labels)} \(value)")
        }
        func add(_ name: String, _ labels: String, _ value: Double?) {
            guard let value, value.isFinite else { return }
            add(name, labels, String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value))
        }
        func add(_ name: String, _ labels: String, _ value: UInt64?) {
            guard let value else { return }
            add(name, labels, String(value))
        }

        if let sample = report.sample {
            let loads = sample.cpuLoad.filter(\.isFinite)
            if !loads.isEmpty {
                add(
                    "darkbloom_hardware_cpu_busy_ratio", chipLabel,
                    loads.reduce(0, +) / Double(loads.count))
            }
            add("darkbloom_hardware_gpu_utilization_ratio", chipLabel, sample.gpu.utilization)
            add("darkbloom_hardware_gpu_frequency_mhz", chipLabel, sample.gpu.frequencyMHz)
            add("darkbloom_hardware_gpu_power_watts", chipLabel, sample.gpu.powerW)
            add("darkbloom_hardware_gpu_provider_share_ratio", chipLabel, sample.gpu.providerShare)
            add("darkbloom_hardware_gpu_memory_in_use_bytes", chipLabel, sample.gpu.memoryInUseBytes)
            add("darkbloom_hardware_ane_active_ratio", chipLabel, sample.ane.active)
            add("darkbloom_hardware_ane_bandwidth_gbps", chipLabel, sample.ane.bandwidthGBps)
            add("darkbloom_hardware_ane_power_watts", chipLabel, sample.ane.powerW)
            add("darkbloom_hardware_memory_used_bytes", chipLabel, sample.memory.usedBytes)
            add("darkbloom_hardware_memory_wired_bytes", chipLabel, sample.memory.wiredBytes)
            add("darkbloom_hardware_memory_bandwidth_gbps", chipLabel, sample.memory.bandwidthGBps)
            if let pressure = sample.memory.pressure {
                add(
                    "darkbloom_hardware_memory_pressure_state",
                    chipLabel + ",state=\"\(pressure.rawValue)\"", "1")
            }
            add(
                "darkbloom_hardware_thermal_state",
                chipLabel + ",state=\"\(sample.thermal.rawValue)\"", "1")
        }

        if let fans = report.fans {
            for fan in fans.fans {
                let labels = chipLabel + ",fan=\"\(fan.index)\""
                add("darkbloom_hardware_fan_actual_rpm", labels, fan.actualRPM)
                add("darkbloom_hardware_fan_min_rpm", labels, fan.minimumRPM)
                add("darkbloom_hardware_fan_max_rpm", labels, fan.maximumRPM)
                add("darkbloom_hardware_fan_target_rpm", labels, fan.targetRPM)
                add(
                    "darkbloom_hardware_fan_mode",
                    labels + ",mode=\"\(escapeLabel(fan.mode))\"", "1")
            }
            for temperature in fans.temperatures {
                add(
                    "darkbloom_hardware_gpu_temperature_celsius",
                    chipLabel + ",sensor=\"\(escapeLabel(temperature.sensor))\"",
                    temperature.celsius)
            }
        }

        return families.keys.sorted().map { name in
            "# TYPE \(name) gauge\n" + families[name]!.joined(separator: "\n") + "\n"
        }.joined()
    }

    static func escapeLabel(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.utf8.count)
        for character in value {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.append(character)
            }
        }
        return escaped
    }
}
