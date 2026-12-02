// Copyright © 2026 Eigen Labs.

import Foundation

/// One startup line per Inkling 2 key this Mac sets (`InklingThoughtBudget`,
/// `InklingMaxTokensCap`): the number the key set, or that its value is
/// ignored. An unset key logs nothing, so a Mac without either key starts
/// exactly as before.
///
/// WHY BESIDE `RetiredKnobWarnings`. These are live keys, not retired ones,
/// so they don't join its list, but they need the same reach: `Start.run()`
/// calls both once per process, before the serving-mode split, so
/// `darkbloom start --local` and the coordinator modes both say which keys
/// took effect. They use the same `config` logger. A set key is not a
/// problem, so it logs at info; only an ignored value is a warning.
///
/// The unified log keeps these lines private (`ProviderLogger`), so `emit`
/// hands them back for `darkbloom start` to echo, as it echoes the retired-knob
/// warnings. A line carries the key's name and, when set, the parsed number
/// only, never the raw value from the environment.
public enum InklingStartupNotices {
    /// One startup line; `warning` when the key's value is ignored.
    public struct Notice: Equatable, Sendable {
        public let warning: Bool
        public let text: String
    }

    /// The lines this environment earns, in a stable order: the thought
    /// budget, then the cap. Pure, so the wording is testable.
    public static func messages(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Notice] {
        var out: [Notice] = []
        if let line = InklingThoughtBudget.startupLine(environment: environment) {
            out.append(Notice(warning: InklingThoughtBudget.macBudget(environment: environment) == nil, text: line))
        }
        if let line = InklingMaxTokensCap.startupLine(environment: environment) {
            out.append(Notice(warning: InklingMaxTokensCap.macCap(environment: environment) == nil, text: line))
        }
        return out
    }

    /// Logs the lines above on the `config` logger (a set key at info, an
    /// ignored value at warning) and hands them back so `darkbloom start` can
    /// echo them. Call once per process, before the serving mode is chosen.
    @discardableResult
    public static func emit(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Notice] {
        let logger = ProviderLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "config")
        let out = messages(environment: environment)
        for notice in out {
            if notice.warning {
                logger.warning(notice.text)
            } else {
                logger.info(notice.text)
            }
        }
        return out
    }
}
