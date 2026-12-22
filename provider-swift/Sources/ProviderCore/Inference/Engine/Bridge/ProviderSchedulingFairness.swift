// Provider admission fairness: keep long prompts from crowding out interactive work and decode incumbents.
//
// Default on (`DARKBLOOM_PROVIDER_SCHED_FAIRNESS=0` disables). The switch is read once when an EngineV2Bridge is built; with it off no controller exists and the
// parent submission path is unchanged. When on, `Controller` classifies each ordinary request by its tokenized
// prompt length and admits long prompts through a bounded FIFO prefill lane while short and standard prompts
// bypass it. It changes admission order and overlap only: request bodies, prompt tokens, sampling and KV
// accounting are untouched. Token/logit parity under changed batch composition is not established by this code or
// its offline benchmark and remains an ON gate.

import Foundation

enum ProviderSchedulingFairness {
    static let switchKey = "DARKBLOOM_PROVIDER_SCHED_FAIRNESS"
    static let shortPromptTokensKey = "DARKBLOOM_PROVIDER_SCHED_FAIRNESS_SHORT_PROMPT_TOKENS"
    static let longPromptTokensKey = "DARKBLOOM_PROVIDER_SCHED_FAIRNESS_LONG_PROMPT_TOKENS"
    static let maxLongPrefillsKey = "DARKBLOOM_PROVIDER_SCHED_FAIRNESS_MAX_LONG_PREFILLS"

    /// The provider-read keys the installed service forwards when set to a non-empty value (`LaunchAgent`). An
    /// explicit empty value is omitted like unset; these parsers resolve both identically.
    static let forwardedEnvironmentKeys = [
        switchKey, shortPromptTokensKey, longPromptTokensKey, maxLongPrefillsKey,
    ]

    enum RequestClass: String, Sendable, Equatable {
        case interactive
        case standard
        case longPrefill
    }

    struct Configuration: Sendable, Equatable {
        static let defaultShortPromptTokens = 2_048
        static let defaultLongPromptTokens = 8_192
        static let defaultMaxConcurrentLongPrefills = 1
        static let maximumTokenThreshold = 1_048_576
        static let maximumLongPrefills = 4
        static let onWords: Set<String> = ["1", "on", "true", "yes"]

        let shortPromptTokens: Int
        let longPromptTokens: Int
        let maxConcurrentLongPrefills: Int

        init(
            shortPromptTokens: Int = Configuration.defaultShortPromptTokens,
            longPromptTokens: Int = Configuration.defaultLongPromptTokens,
            maxConcurrentLongPrefills: Int = Configuration.defaultMaxConcurrentLongPrefills
        ) {
            let short = min(max(shortPromptTokens, 1), Self.maximumTokenThreshold)
            self.shortPromptTokens = short
            self.longPromptTokens = min(max(longPromptTokens, short), Self.maximumTokenThreshold)
            self.maxConcurrentLongPrefills = min(max(maxConcurrentLongPrefills, 1), Self.maximumLongPrefills)
        }

        static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
            guard let raw = environment[switchKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                !raw.isEmpty
            else { return true }
            return !["0", "false", "no", "off"].contains(raw)
        }

        /// Nil when the switch is off or unset. Invalid numeric values keep that key's default, independently of
        /// each other; the switch alone decides whether the parent path runs.
        static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> Configuration? {
            guard isEnabled(environment: environment) else { return nil }
            let short = integer(
                environment[shortPromptTokensKey], default: defaultShortPromptTokens,
                range: 1...maximumTokenThreshold)
            let long = integer(
                environment[longPromptTokensKey], default: max(defaultLongPromptTokens, short),
                range: short...maximumTokenThreshold)
            let maxLong = integer(
                environment[maxLongPrefillsKey], default: defaultMaxConcurrentLongPrefills,
                range: 1...maximumLongPrefills)
            return Configuration(shortPromptTokens: short, longPromptTokens: long, maxConcurrentLongPrefills: maxLong)
        }

        private static func integer(_ raw: String?, default fallback: Int, range: ClosedRange<Int>) -> Int {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let value = Int(trimmed), range.contains(value)
            else { return fallback }
            return value
        }
    }

    struct Waiter: Sendable, Equatable {
        let id: String
        let promptTokens: Int
        let sequence: UInt64
    }

    enum Admission: Sendable, Equatable {
        case bypass(RequestClass)
        case admittedLong
        case queued
    }

    struct Counters: Sendable, Equatable {
        var bypassedInteractive = 0
        var bypassedStandard = 0
        var admittedLong = 0
        var queuedLong = 0
        var promotedLong = 0
        var cancelledQueued = 0
        var completedLong = 0
        var peakActiveLong = 0
        var peakWaitingLong = 0
    }

    /// Synchronous admission policy, owned by one EngineV2Bridge actor. IDs are the bridge's normalized request
    /// IDs. Long-prefill waiters are FIFO, so continuous interactive or long traffic cannot starve an earlier long
    /// prompt; short and standard requests never consume or wait for a long-prefill slot.
    struct Controller: Sendable {
        let configuration: Configuration
        private(set) var activeLongPrefills: Set<String> = []
        private(set) var waiters: [Waiter] = []
        private(set) var counters = Counters()
        private var nextSequence: UInt64 = 0

        init(configuration: Configuration) {
            self.configuration = configuration
        }

        init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
            guard let configuration = Configuration.resolve(environment: environment) else { return nil }
            self.init(configuration: configuration)
        }

        func classify(promptTokens: Int) -> RequestClass {
            if promptTokens <= configuration.shortPromptTokens { return .interactive }
            if promptTokens < configuration.longPromptTokens { return .standard }
            return .longPrefill
        }

        func isWaiting(id: String) -> Bool {
            waiters.contains { $0.id == id }
        }

        mutating func requestAdmission(id: String, promptTokens: Int) -> Admission {
            let requestClass = classify(promptTokens: promptTokens)
            switch requestClass {
            case .interactive:
                counters.bypassedInteractive += 1
                return .bypass(.interactive)
            case .standard:
                counters.bypassedStandard += 1
                return .bypass(.standard)
            case .longPrefill:
                if waiters.isEmpty,
                   activeLongPrefills.count < configuration.maxConcurrentLongPrefills,
                   !activeLongPrefills.contains(id) {
                    activeLongPrefills.insert(id)
                    counters.admittedLong += 1
                    updatePeaks()
                    return .admittedLong
                }
                nextSequence &+= 1
                waiters.append(Waiter(id: id, promptTokens: promptTokens, sequence: nextSequence))
                counters.queuedLong += 1
                updatePeaks()
                return .queued
            }
        }

        /// Removes a queued waiter. A request that was already promoted is not removed here: its permit is
        /// released by the bridge when the submission ends.
        @discardableResult
        mutating func cancelWaiting(id: String) -> Bool {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return false }
            waiters.remove(at: index)
            counters.cancelledQueued += 1
            return true
        }

        /// Releases `id`'s long-prefill permit (first token, terminal end, refusal or cancellation) and promotes
        /// queued FIFO waiters into any free slots, returning their IDs in admission order. Idempotent and a
        /// no-op for non-long or unknown IDs.
        @discardableResult
        mutating func finishLongPrefill(id: String) -> [String] {
            guard activeLongPrefills.remove(id) != nil else { return [] }
            counters.completedLong += 1
            var promoted: [String] = []
            while activeLongPrefills.count < configuration.maxConcurrentLongPrefills, !waiters.isEmpty {
                let next = waiters.removeFirst()
                guard !activeLongPrefills.contains(next.id) else { continue }
                activeLongPrefills.insert(next.id)
                counters.promotedLong += 1
                promoted.append(next.id)
            }
            updatePeaks()
            return promoted
        }

        mutating func reset() {
            activeLongPrefills.removeAll()
            waiters.removeAll()
            counters = Counters()
            nextSequence = 0
        }

        private mutating func updatePeaks() {
            counters.peakActiveLong = max(counters.peakActiveLong, activeLongPrefills.count)
            counters.peakWaitingLong = max(counters.peakWaitingLong, waiters.count)
        }
    }
}
