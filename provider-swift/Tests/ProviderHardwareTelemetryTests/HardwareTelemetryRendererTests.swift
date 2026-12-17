import DarkbloomHardwareLoad
import Foundation
import Testing

@testable import ProviderHardwareTelemetry

@Suite("Hardware telemetry switch and Prometheus renderer")
struct HardwareTelemetryRendererTests {
    @Test("switch is opt-in on words only; unset and off words stay off")
    func switchParsing() {
        let key = HardwareTelemetrySwitch.environmentKey
        #expect(key == "DARKBLOOM_HARDWARE_TELEMETRY")
        for on in ["1", "on", "ON", " true ", "yes", "True"] {
            #expect(HardwareTelemetrySwitch.isEnabled(environment: [key: on]))
        }
        for off in ["", "0", "off", "false", "no", "2", "enabled", "on off"] {
            #expect(!HardwareTelemetrySwitch.isEnabled(environment: [key: off]))
        }
        #expect(!HardwareTelemetrySwitch.isEnabled(environment: [:]))
        #expect(!HardwareTelemetrySwitch.isEnabled(environment: ["DARKBLOOM_OTHER": "1"]))
    }

    @Test("switch off returns no provider and never touches hardware")
    func switchOffReturnsNilProvider() {
        #expect(
            HardwareTelemetryObserver.liveMetricsProvider(
                environment: ["DARKBLOOM_HARDWARE_TELEMETRY": "0"]) == nil)
    }

    @Test("chip family label is low-cardinality and unknown chips fall back")
    func chipFamilyLabels() {
        #expect(fixtureTopology.chipFamilyLabel == "m4")
        func topology(_ chip: String) -> HardwareTopology {
            HardwareTopology(
                chip: chip, model: "", cpu: .init(tiers: [], clusters: []),
                gpu: .init(cores: nil, groups: [], maxMHz: nil), anePresent: false,
                memoryTotalBytes: 0)
        }
        #expect(topology("Apple M3 Ultra").chipFamilyLabel == "m3")
        #expect(topology("Apple M5 Max").chipFamilyLabel == "m5")
        #expect(topology("Apple M1").chipFamilyLabel == "m1")
        #expect(topology("Apple A18").chipFamilyLabel == "unknown")
        #expect(topology("").chipFamilyLabel == "unknown")
    }

    @Test("full report renders sorted valid Prometheus families with bounded labels")
    func fullReportRender() {
        let report = HardwareTelemetryReport(
            chipFamily: fixtureTopology.chipFamilyLabel, sample: fixtureSample(),
            fans: fixtureFans())
        let text = HardwareTelemetryPrometheusRenderer.render(report)
        expectPrometheusShapedLines(text)
        let lines = text.split(separator: "\n").map(String.init)
        let headers = lines.filter { $0.hasPrefix("# TYPE ") }
        #expect(headers == headers.sorted())
        #expect(headers.allSatisfy { $0.hasSuffix(" gauge") })
        #expect(Set(headers).count == headers.count)
        #expect(headers.contains("# TYPE darkbloom_hardware_cpu_busy_ratio gauge"))
        #expect(lines.contains(#"darkbloom_hardware_cpu_busy_ratio{chip_family="m4"} 0.300"#))
        #expect(lines.contains(#"darkbloom_hardware_gpu_utilization_ratio{chip_family="m4"} 0.500"#))
        #expect(lines.contains(#"darkbloom_hardware_gpu_frequency_mhz{chip_family="m4"} 1200.000"#))
        #expect(lines.contains(#"darkbloom_hardware_gpu_power_watts{chip_family="m4"} 42.500"#))
        #expect(lines.contains(#"darkbloom_hardware_gpu_provider_share_ratio{chip_family="m4"} 0.250"#))
        #expect(lines.contains(#"darkbloom_hardware_gpu_memory_in_use_bytes{chip_family="m4"} 1024"#))
        #expect(lines.contains(#"darkbloom_hardware_ane_active_ratio{chip_family="m4"} 0.500"#))
        #expect(lines.contains(#"darkbloom_hardware_ane_bandwidth_gbps{chip_family="m4"} 12.500"#))
        #expect(lines.contains(#"darkbloom_hardware_ane_power_watts{chip_family="m4"} 3.250"#))
        #expect(lines.contains(#"darkbloom_hardware_memory_used_bytes{chip_family="m4"} 2048"#))
        #expect(lines.contains(#"darkbloom_hardware_memory_wired_bytes{chip_family="m4"} 1024"#))
        #expect(lines.contains(#"darkbloom_hardware_memory_bandwidth_gbps{chip_family="m4"} 100.000"#))
        #expect(lines.contains(#"darkbloom_hardware_memory_pressure_state{chip_family="m4",state="normal"} 1"#))
        #expect(lines.contains(#"darkbloom_hardware_thermal_state{chip_family="m4",state="fair"} 1"#))
        #expect(lines.contains(#"darkbloom_hardware_fan_actual_rpm{chip_family="m4",fan="0"} 1500.000"#))
        #expect(lines.contains(#"darkbloom_hardware_fan_target_rpm{chip_family="m4",fan="1"} 1500.000"#))
        #expect(lines.contains(#"darkbloom_hardware_fan_min_rpm{chip_family="m4",fan="0"} 1200.000"#))
        #expect(lines.contains(#"darkbloom_hardware_fan_max_rpm{chip_family="m4",fan="1"} 5500.000"#))
        #expect(lines.contains(#"darkbloom_hardware_fan_mode{chip_family="m4",fan="0",mode="automatic"} 1"#))
        #expect(lines.contains(#"darkbloom_hardware_fan_mode{chip_family="m4",fan="1",mode="manual"} 1"#))
        #expect(lines.contains(#"darkbloom_hardware_gpu_temperature_celsius{chip_family="m4",sensor="Tg0G"} 50.500"#))
        #expect(lines.contains(#"darkbloom_hardware_gpu_temperature_celsius{chip_family="m4",sensor="Tg0H"} 48.250"#))
        let labelNames = Set(
            text.matches(of: #/([a-zA-Z_][a-zA-Z0-9_]*)="/#).map { String($0.1) })
        #expect(labelNames.isSubset(of: ["chip_family", "fan", "sensor", "mode", "state"]))
        #expect(!text.contains("provider_id"))
        #expect(text.hasSuffix("\n") && !text.hasSuffix("\n\n"))
    }

    @Test("missing readings are omitted, never zero-filled")
    func missingReadingsAreOmitted() {
        let minimal = HardwareSample(
            sampledAt: Date(timeIntervalSince1970: 1_800_000_000), interval: .seconds(1),
            thermal: .nominal)
        let text = HardwareTelemetryPrometheusRenderer.render(
            HardwareTelemetryReport(chipFamily: "m3", sample: minimal, fans: nil))
        expectPrometheusShapedLines(text)
        #expect(text.contains(#"darkbloom_hardware_thermal_state{chip_family="m3",state="nominal"} 1"#))
        for absent in ["cpu_busy", "gpu_", "ane_", "memory_", "fan_"] {
            #expect(!text.contains("darkbloom_hardware_\(absent)"))
        }
    }

    @Test("non-finite values are omitted")
    func nonFiniteOmitted() {
        let sample = fixtureSample(
            cpuLoad: [.nan, 0.5], gpuUtilization: .nan, gpuPowerW: .infinity,
            anePower: -.infinity, memoryBandwidth: .nan)
        let text = HardwareTelemetryPrometheusRenderer.render(
            HardwareTelemetryReport(chipFamily: "m4", sample: sample, fans: nil))
        expectPrometheusShapedLines(text)
        #expect(text.contains(#"darkbloom_hardware_cpu_busy_ratio{chip_family="m4"} 0.500"#))
        #expect(!text.contains("gpu_utilization_ratio"))
        #expect(!text.contains("gpu_power_watts"))
        #expect(!text.contains("ane_power_watts"))
        #expect(!text.contains("memory_bandwidth_gbps"))
    }

    @Test("empty report renders nothing so the parent body stays byte-identical")
    func emptyReport() {
        #expect(
            HardwareTelemetryPrometheusRenderer.render(
                HardwareTelemetryReport(chipFamily: "m4", sample: nil, fans: nil)) == "")
        #expect(
            HardwareTelemetryPrometheusRenderer.render(
                HardwareTelemetryReport(
                    chipFamily: "m4", sample: nil,
                    fans: FanTelemetryReading(fans: [], temperatures: []))).isEmpty)
    }

    @Test("labels are escaped")
    func labelEscaping() {
        #expect(HardwareTelemetryPrometheusRenderer.escapeLabel("a\"b\\c\nd") == "a\\\"b\\\\c\\nd")
    }
}
