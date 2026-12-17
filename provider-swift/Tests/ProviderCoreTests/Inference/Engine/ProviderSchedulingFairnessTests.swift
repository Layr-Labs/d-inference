import Foundation
import Testing

@testable import ProviderCore

@Suite("Provider scheduling fairness policy")
struct ProviderSchedulingFairnessTests {
    @Test("switch is default on with off-word rollback")
    func switchParsing() {
        #expect(ProviderSchedulingFairness.Configuration.resolve(environment: [:]) == ProviderSchedulingFairness.Configuration())
        for value in ["0", "off", "false", "no", " OFF ", "\t0\n"] {
            #expect(ProviderSchedulingFairness.Configuration.resolve(
                environment: [ProviderSchedulingFairness.switchKey: value]) == nil, "\(value)")
        }
        for value in ["", "  ", "1", "on", "ON", " true ", "Yes", "TRUE"] {
            let configuration = ProviderSchedulingFairness.Configuration.resolve(
                environment: [ProviderSchedulingFairness.switchKey: value])
            #expect(configuration == ProviderSchedulingFairness.Configuration(), "\(value)")
        }
    }

    @Test("numeric overrides parse independently and fall back to defaults")
    func numericParsing() {
        let enabled = [ProviderSchedulingFairness.switchKey: "1"]
        var environment = enabled
        environment[ProviderSchedulingFairness.shortPromptTokensKey] = " 512 "
        environment[ProviderSchedulingFairness.longPromptTokensKey] = "4096"
        environment[ProviderSchedulingFairness.maxLongPrefillsKey] = "2"
        #expect(ProviderSchedulingFairness.Configuration.resolve(environment: environment) ==
            ProviderSchedulingFairness.Configuration(
                shortPromptTokens: 512, longPromptTokens: 4096, maxConcurrentLongPrefills: 2))

        environment[ProviderSchedulingFairness.shortPromptTokensKey] = "0"
        environment[ProviderSchedulingFairness.longPromptTokensKey] = "not-a-number"
        environment[ProviderSchedulingFairness.maxLongPrefillsKey] = "9"
        #expect(ProviderSchedulingFairness.Configuration.resolve(environment: environment) ==
            ProviderSchedulingFairness.Configuration())

        environment[ProviderSchedulingFairness.shortPromptTokensKey] = "16384"
        environment[ProviderSchedulingFairness.longPromptTokensKey] = "4096"
        environment[ProviderSchedulingFairness.maxLongPrefillsKey] = "0"
        #expect(ProviderSchedulingFairness.Configuration.resolve(environment: environment) ==
            ProviderSchedulingFairness.Configuration(
                shortPromptTokens: 16_384, longPromptTokens: 16_384, maxConcurrentLongPrefills: 1))
    }

    @Test("request classes split at the short and long prompt thresholds")
    func classification() {
        let controller = ProviderSchedulingFairness.Controller(
            configuration: .init(shortPromptTokens: 4, longPromptTokens: 8, maxConcurrentLongPrefills: 1))
        #expect(controller.classify(promptTokens: 0) == .interactive)
        #expect(controller.classify(promptTokens: 4) == .interactive)
        #expect(controller.classify(promptTokens: 5) == .standard)
        #expect(controller.classify(promptTokens: 7) == .standard)
        #expect(controller.classify(promptTokens: 8) == .longPrefill)
        #expect(controller.classify(promptTokens: 8_192) == .longPrefill)
    }

    @Test("short and standard prompts bypass an active and queued long-prefill lane")
    func bypassDoesNotConsumeLongSlots() {
        var controller = ProviderSchedulingFairness.Controller(
            configuration: .init(shortPromptTokens: 4, longPromptTokens: 8, maxConcurrentLongPrefills: 1))
        #expect(controller.requestAdmission(id: "long-1", promptTokens: 8) == .admittedLong)
        #expect(controller.requestAdmission(id: "long-2", promptTokens: 8) == .queued)
        #expect(controller.requestAdmission(id: "short", promptTokens: 3) == .bypass(.interactive))
        #expect(controller.requestAdmission(id: "standard", promptTokens: 5) == .bypass(.standard))
        #expect(controller.activeLongPrefills == ["long-1"])
        #expect(controller.waiters.map(\.id) == ["long-2"])
        #expect(controller.waiters.map(\.sequence) == [1])
        #expect(controller.counters.bypassedInteractive == 1)
        #expect(controller.counters.bypassedStandard == 1)
        #expect(controller.counters.admittedLong == 1)
        #expect(controller.counters.queuedLong == 1)
    }

    @Test("long prefills queue FIFO and its single slot promotes one at a time")
    func fifoPromotionSingleSlot() {
        var controller = ProviderSchedulingFairness.Controller(
            configuration: .init(shortPromptTokens: 4, longPromptTokens: 8, maxConcurrentLongPrefills: 1))
        #expect(controller.requestAdmission(id: "long-1", promptTokens: 9) == .admittedLong)
        #expect(controller.requestAdmission(id: "long-2", promptTokens: 8) == .queued)
        #expect(controller.requestAdmission(id: "long-3", promptTokens: 10) == .queued)
        #expect(controller.waiters.map(\.id) == ["long-2", "long-3"])
        #expect(controller.waiters.map(\.promptTokens) == [8, 10])
        #expect(controller.finishLongPrefill(id: "long-1") == ["long-2"])
        #expect(controller.activeLongPrefills == ["long-2"])
        #expect(controller.waiters.map(\.id) == ["long-3"])
        #expect(controller.finishLongPrefill(id: "long-1").isEmpty)
        #expect(controller.finishLongPrefill(id: "short").isEmpty)
        #expect(controller.finishLongPrefill(id: "long-2") == ["long-3"])
        #expect(controller.activeLongPrefills == ["long-3"])
        #expect(controller.waiters.isEmpty)
        #expect(controller.finishLongPrefill(id: "long-3").isEmpty)
        #expect(controller.activeLongPrefills.isEmpty)
        #expect(controller.counters.promotedLong == 2)
        #expect(controller.counters.completedLong == 3)
        #expect(controller.counters.peakActiveLong == 1)
        #expect(controller.counters.peakWaitingLong == 2)
    }

    @Test("a two-slot lane admits two long prefills and promotes FIFO as each completes")
    func twoLongSlots() {
        var controller = ProviderSchedulingFairness.Controller(
            configuration: .init(shortPromptTokens: 4, longPromptTokens: 8, maxConcurrentLongPrefills: 2))
        #expect(controller.requestAdmission(id: "a", promptTokens: 8) == .admittedLong)
        #expect(controller.requestAdmission(id: "b", promptTokens: 8) == .admittedLong)
        #expect(controller.requestAdmission(id: "c", promptTokens: 8) == .queued)
        #expect(controller.requestAdmission(id: "d", promptTokens: 8) == .queued)
        #expect(controller.activeLongPrefills == ["a", "b"])
        #expect(controller.finishLongPrefill(id: "b") == ["c"])
        #expect(controller.activeLongPrefills == ["a", "c"])
        #expect(controller.finishLongPrefill(id: "a") == ["d"])
        #expect(controller.activeLongPrefills == ["c", "d"])
        #expect(controller.waiters.isEmpty)
        #expect(controller.counters.peakActiveLong == 2)
    }

    @Test("cancelling a queued long prompt removes it without promoting or leaking a slot")
    func cancelQueued() {
        var controller = ProviderSchedulingFairness.Controller(
            configuration: .init(shortPromptTokens: 4, longPromptTokens: 8, maxConcurrentLongPrefills: 1))
        #expect(controller.requestAdmission(id: "long-1", promptTokens: 8) == .admittedLong)
        #expect(controller.requestAdmission(id: "long-2", promptTokens: 8) == .queued)
        #expect(controller.requestAdmission(id: "long-3", promptTokens: 8) == .queued)
        let cancelledFirst = controller.cancelWaiting(id: "long-2")
        let cancelledAgain = controller.cancelWaiting(id: "long-2")
        let cancelledActive = controller.cancelWaiting(id: "long-1")
        #expect(cancelledFirst)
        #expect(!cancelledAgain)
        #expect(!cancelledActive)
        #expect(controller.waiters.map(\.id) == ["long-3"])
        #expect(controller.activeLongPrefills == ["long-1"])
        #expect(controller.finishLongPrefill(id: "long-1") == ["long-3"])
        #expect(controller.counters.cancelledQueued == 1)
    }

    @Test("reset clears active waiters and counters")
    func reset() {
        var controller = ProviderSchedulingFairness.Controller(
            configuration: .init(shortPromptTokens: 4, longPromptTokens: 8, maxConcurrentLongPrefills: 1))
        _ = controller.requestAdmission(id: "long-1", promptTokens: 8)
        _ = controller.requestAdmission(id: "long-2", promptTokens: 8)
        controller.reset()
        #expect(controller.activeLongPrefills.isEmpty)
        #expect(controller.waiters.isEmpty)
        #expect(controller.counters == ProviderSchedulingFairness.Counters())
        #expect(controller.requestAdmission(id: "long-3", promptTokens: 8) == .admittedLong)
    }

    @Test("the LaunchAgent forwards every fairness key at its explicit value")
    func launchAgentForwarding() {
        let environment: [String: String] = [
            ProviderSchedulingFairness.switchKey: "1",
            ProviderSchedulingFairness.shortPromptTokensKey: "512",
            ProviderSchedulingFairness.longPromptTokensKey: "4096",
            ProviderSchedulingFairness.maxLongPrefillsKey: "2",
        ]
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        }
        let forwarded = LaunchAgent.passthroughEnvironment(from: environment)
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys {
            #expect(forwarded[key] == environment[key], "\(key)")
        }
        #expect(ProviderSchedulingFairness.Configuration.resolve(
            environment: forwarded) == ProviderSchedulingFairness.Configuration(
                shortPromptTokens: 512, longPromptTokens: 4096, maxConcurrentLongPrefills: 2))

        // Explicit 0 survives; the generic passthrough drops an explicit empty value, which resolves like unset.
        var explicitZero: [String: String] = [ProviderSchedulingFairness.switchKey: "0"]
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys where key != ProviderSchedulingFairness.switchKey {
            explicitZero[key] = "0"
        }
        let forwardedZero = LaunchAgent.passthroughEnvironment(from: explicitZero)
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys {
            #expect(forwardedZero[key] == "0", "\(key)")
        }
        #expect(ProviderSchedulingFairness.Configuration.resolve(environment: forwardedZero) == nil)

        var explicitEmpty: [String: String] = [:]
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys { explicitEmpty[key] = "" }
        let forwardedEmpty = LaunchAgent.passthroughEnvironment(from: explicitEmpty)
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys {
            #expect(forwardedEmpty[key] == nil, "\(key)")
            #expect(ProviderSchedulingFairness.Configuration.resolve(environment: forwardedEmpty)
                == ProviderSchedulingFairness.Configuration.resolve(environment: explicitEmpty), "\(key)")
        }

        var enabledEmptyNumbers: [String: String] = [ProviderSchedulingFairness.switchKey: "1"]
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys where key != ProviderSchedulingFairness.switchKey {
            enabledEmptyNumbers[key] = ""
        }
        let forwardedEnabledEmptyNumbers = LaunchAgent.passthroughEnvironment(from: enabledEmptyNumbers)
        #expect(forwardedEnabledEmptyNumbers[ProviderSchedulingFairness.switchKey] == "1")
        for key in ProviderSchedulingFairness.forwardedEnvironmentKeys where key != ProviderSchedulingFairness.switchKey {
            #expect(forwardedEnabledEmptyNumbers[key] == nil, "\(key)")
        }
        #expect(ProviderSchedulingFairness.Configuration.resolve(environment: forwardedEnabledEmptyNumbers)
            == ProviderSchedulingFairness.Configuration.resolve(environment: enabledEmptyNumbers))
    }
}
