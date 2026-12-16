import Foundation
import Testing

@testable import ProviderCore

/// Deterministic offline replay of the provider fairness gate against a simple engine slot/service-time MODEL.
/// It drives the production `ProviderSchedulingFairness.Controller` and changes no hardware or weights; every
/// number it prints is a model result, not a hardware measurement.
struct SchedulingFairnessSimulation {
    struct Arrival: Sendable {
        let id: String
        let atMs: Double
        let promptTokens: Int
        let maxOutputTokens: Int
    }

    struct Scenario: Sendable {
        let name: String
        let maxConcurrentRows: Int
        let prefillTokensPerSecond: Double
        let decodeStepMs: Double
        let fairness: ProviderSchedulingFairness.Configuration
        let arrivals: [Arrival]
    }

    struct Metrics: Codable, Equatable, Sendable {
        let interactiveMeanTTFTMs: Double
        let interactiveMaxTTFTMs: Double
        let longMeanTTFTMs: Double
        let longMaxTTFTMs: Double
        let longAdmissionOrder: [String]
        let peakLongAdmitted: Int
        let maxLongQueueDelayMs: Double
        let completedAll: Bool
    }

    struct ScenarioReport: Codable, Equatable, Sendable {
        let name: String
        let parent: Metrics
        let fairness: Metrics
    }

    struct Report: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let model: String
        let note: String
        let scenarios: [ScenarioReport]

        func jsonString() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
    }

    static let schemaVersion = 1
    static let modelDescription =
        "MODEL: each request occupies one of maxConcurrentRows FIFO slots for promptTokens/prefillTPS + "
        + "maxOutputTokens*decodeStepMs; decode throughput does not vary with batch width; not a hardware measurement"

    private struct RunningRow {
        let id: String
        let firstTokenTime: Double
        let finishTime: Double
        var firstTokenFired: Bool = false
    }

    struct ArmResult {
        let metrics: Metrics
    }

    static func run(_ scenario: Scenario, fairnessEnabled: Bool) -> ArmResult {
        let arrivals = scenario.arrivals.enumerated().sorted {
            $0.element.atMs == $1.element.atMs ? $0.offset < $1.offset : $0.element.atMs < $1.element.atMs
        }.map(\.element)
        let classification = ProviderSchedulingFairness.Controller(configuration: scenario.fairness)
        var controller = fairnessEnabled ? ProviderSchedulingFairness.Controller(configuration: scenario.fairness) : nil
        let isInteractive = Dictionary(uniqueKeysWithValues: arrivals.map {
            ($0.id, classification.classify(promptTokens: $0.promptTokens) == .interactive)
        })
        let isLong = Dictionary(uniqueKeysWithValues: arrivals.map {
            ($0.id, classification.classify(promptTokens: $0.promptTokens) == .longPrefill)
        })
        let byID = Dictionary(uniqueKeysWithValues: arrivals.map { ($0.id, $0) })

        var now = 0.0
        var arrivalIndex = 0
        var engineWaiting: [String] = []
        var running: [RunningRow] = []
        var admittedAt: [String: Double] = [:]
        var firstTokenAt: [String: Double] = [:]
        var completed: [String: Double] = [:]
        var longAdmissionOrder: [String] = []
        var queuedAt: [String: Double] = [:]
        var iterations = 0

        func admitToEngine(_ id: String, at time: Double) {
            engineWaiting.append(id)
            admittedAt[id] = time
            if isLong[id] == true { longAdmissionOrder.append(id) }
            queuedAt[id] = nil
        }

        func processArrivals(at time: Double) {
            while arrivalIndex < arrivals.count, arrivals[arrivalIndex].atMs <= time + 1e-9 {
                let arrival = arrivals[arrivalIndex]
                arrivalIndex += 1
                guard controller != nil else {
                    admitToEngine(arrival.id, at: time)
                    continue
                }
                let decision = controller!.requestAdmission(id: arrival.id, promptTokens: arrival.promptTokens)
                switch decision {
                case .bypass, .admittedLong:
                    admitToEngine(arrival.id, at: time)
                case .queued:
                    queuedAt[arrival.id] = time
                }
            }
        }

        func fillSlots(at time: Double) {
            while running.count < scenario.maxConcurrentRows, !engineWaiting.isEmpty {
                let id = engineWaiting.removeFirst()
                let arrival = byID[id]!
                let promptMs = Double(arrival.promptTokens) / scenario.prefillTokensPerSecond * 1_000
                let decodeMs = Double(arrival.maxOutputTokens) * scenario.decodeStepMs
                let firstToken = time + promptMs
                let finish = max(firstToken, time + promptMs + decodeMs)
                running.append(RunningRow(id: id, firstTokenTime: firstToken, finishTime: finish))
                if firstTokenAt[id] == nil {
                    firstTokenAt[id] = firstToken
                }
            }
        }

        while true {
            iterations += 1
            if iterations > 10_000 { break }
            var nextTime = Double.infinity
            if arrivalIndex < arrivals.count {
                nextTime = min(nextTime, arrivals[arrivalIndex].atMs)
            }
            for row in running {
                if !row.firstTokenFired { nextTime = min(nextTime, row.firstTokenTime) }
                nextTime = min(nextTime, row.finishTime)
            }
            if nextTime.isInfinite { break }
            now = max(now, nextTime)

            processArrivals(at: now)

            var promotedNow: [String] = []
            if fairnessEnabled {
                for index in running.indices where !running[index].firstTokenFired
                    && running[index].firstTokenTime <= now + 1e-9
                {
                    running[index].firstTokenFired = true
                    let id = running[index].id
                    firstTokenAt[id] = running[index].firstTokenTime
                    if controller != nil, isLong[id] == true {
                        promotedNow.append(contentsOf: controller!.finishLongPrefill(id: id))
                    }
                }
                for id in promotedNow {
                    admitToEngine(id, at: now)
                }
            } else {
                for index in running.indices where !running[index].firstTokenFired
                    && running[index].firstTokenTime <= now + 1e-9
                {
                    running[index].firstTokenFired = true
                    firstTokenAt[running[index].id] = running[index].firstTokenTime
                }
            }

            var finishedNow = false
            for row in running where row.finishTime <= now + 1e-9 {
                completed[row.id] = row.finishTime
                finishedNow = true
            }
            if finishedNow {
                running.removeAll { $0.finishTime <= now + 1e-9 }
            }
            fillSlots(at: now)
        }

        let interactiveTTFT = arrivals.filter { isInteractive[$0.id] == true }.compactMap { id -> Double? in
            guard let first = firstTokenAt[id.id], admittedAt[id.id] != nil else { return nil }
            return max(0, first - id.atMs)
        }
        let longTTFT = arrivals.filter { isLong[$0.id] == true }.map { arrival -> Double in
            guard let first = firstTokenAt[arrival.id] else { return .infinity }
            _ = arrival
            return max(0, first - arrival.atMs)
        }
        let longQueueDelays = arrivals.filter { isLong[$0.id] == true }.compactMap { arrival -> Double? in
            guard let admitted = admittedAt[arrival.id] else { return nil }
            return max(0, admitted - arrival.atMs)
        }
        let peakLong = peakConcurrentLongPrefills(
            ids: arrivals.filter { isLong[$0.id] == true }.map(\.id),
            admittedAt: admittedAt, firstTokenAt: firstTokenAt)

        func mean(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            return values.reduce(0, +) / Double(values.count)
        }
        func maxOrZero(_ values: [Double]) -> Double {
            values.max() ?? 0
        }
        let metrics = Metrics(
            interactiveMeanTTFTMs: mean(interactiveTTFT),
            interactiveMaxTTFTMs: maxOrZero(interactiveTTFT),
            longMeanTTFTMs: mean(longTTFT),
            longMaxTTFTMs: maxOrZero(longTTFT),
            longAdmissionOrder: longAdmissionOrder,
            peakLongAdmitted: peakLong,
            maxLongQueueDelayMs: maxOrZero(longQueueDelays),
            completedAll: completed.count == arrivals.count)
        return ArmResult(metrics: metrics)
    }

    private static func peakConcurrentLongPrefills(
        ids: [String], admittedAt: [String: Double], firstTokenAt: [String: Double]
    ) -> Int {
        var events: [(Double, Int)] = []
        for id in ids {
            guard let start = admittedAt[id], let end = firstTokenAt[id] ?? admittedAt[id] else { continue }
            events.append((start, 1))
            events.append((max(start, end), -1))
        }
        events.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        var current = 0
        var peak = 0
        for (_, delta) in events {
            current += delta
            peak = max(peak, current)
        }
        return peak
    }

    static let fairnessConfiguration = ProviderSchedulingFairness.Configuration(
        shortPromptTokens: 2_048, longPromptTokens: 8_192, maxConcurrentLongPrefills: 1)

    static let mixedScenario = Scenario(
        name: "mixed-interactive-beside-long-burst",
        maxConcurrentRows: 4,
        prefillTokensPerSecond: 2_500,
        decodeStepMs: 12.3,
        fairness: fairnessConfiguration,
        arrivals: [
            Arrival(id: "incumbent", atMs: 0, promptTokens: 1_024, maxOutputTokens: 300),
            Arrival(id: "long-0", atMs: 100, promptTokens: 16_384, maxOutputTokens: 64),
            Arrival(id: "long-1", atMs: 110, promptTokens: 16_384, maxOutputTokens: 64),
            Arrival(id: "long-2", atMs: 120, promptTokens: 16_384, maxOutputTokens: 64),
            Arrival(id: "short-0", atMs: 150, promptTokens: 128, maxOutputTokens: 32),
            Arrival(id: "short-1", atMs: 250, promptTokens: 128, maxOutputTokens: 32),
            Arrival(id: "short-2", atMs: 350, promptTokens: 128, maxOutputTokens: 32),
            Arrival(id: "standard-0", atMs: 450, promptTokens: 4_096, maxOutputTokens: 32),
        ])

    static let longOnlyScenario = Scenario(
        name: "long-only-burst",
        maxConcurrentRows: 4,
        prefillTokensPerSecond: 2_500,
        decodeStepMs: 12.3,
        fairness: fairnessConfiguration,
        arrivals: [
            Arrival(id: "long-0", atMs: 0, promptTokens: 16_384, maxOutputTokens: 64),
            Arrival(id: "long-1", atMs: 10, promptTokens: 16_384, maxOutputTokens: 64),
            Arrival(id: "long-2", atMs: 20, promptTokens: 16_384, maxOutputTokens: 64),
        ])

    static func benchmarkReport() -> Report {
        let scenarios = [mixedScenario, longOnlyScenario].map { scenario in
            ScenarioReport(
                name: scenario.name,
                parent: run(scenario, fairnessEnabled: false).metrics,
                fairness: run(scenario, fairnessEnabled: true).metrics)
        }
        return Report(
            schemaVersion: schemaVersion, model: modelDescription,
            note: "Derived offline unit-cost replay using the production ProviderSchedulingFairness.Controller; "
                + "hardware runs are UNRUN. Enable only for mixed workloads; long-only bursts trade long TTFT for no gain.",
            scenarios: scenarios)
    }
}

@Suite("Scheduling fairness deterministic benchmark")
struct SchedulingFairnessBenchmarkTests {
    @Test("replay is deterministic and the gate bounds long admission while protecting interactive TTFT")
    func benchmarkReplay() throws {
        let report = SchedulingFairnessSimulation.benchmarkReport()
        let firstJSON = try report.jsonString()
        let secondJSON = try SchedulingFairnessSimulation.benchmarkReport().jsonString()
        #expect(firstJSON == secondJSON)
        print(firstJSON)

        #expect(report.schemaVersion == 1)
        let mixed = try #require(report.scenarios.first { $0.name == "mixed-interactive-beside-long-burst" })
        #expect(mixed.parent.completedAll)
        #expect(mixed.fairness.completedAll)
        #expect(mixed.fairness.peakLongAdmitted == 1)
        #expect(mixed.parent.peakLongAdmitted == 3)
        #expect(mixed.fairness.longAdmissionOrder == ["long-0", "long-1", "long-2"])
        #expect(mixed.fairness.interactiveMaxTTFTMs < mixed.parent.interactiveMaxTTFTMs)
        #expect(mixed.fairness.maxLongQueueDelayMs > 0)
        #expect(mixed.fairness.longMaxTTFTMs >= mixed.parent.longMaxTTFTMs)

        let longOnly = try #require(report.scenarios.first { $0.name == "long-only-burst" })
        #expect(longOnly.fairness.peakLongAdmitted == 1)
        #expect(longOnly.parent.peakLongAdmitted == 3)
        #expect(longOnly.fairness.longAdmissionOrder == ["long-0", "long-1", "long-2"])
    }
}
