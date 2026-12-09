// Copyright © 2026 Eigen Labs.

import Foundation

/// Autopilot's expiring exclusions: models this Mac keeps unloaded because an
/// operation that unloaded them asked for it (`ModelAutopilotCommand.excludeSeconds`).
/// While one lasts, the selected-model recovery does not bring the model back,
/// the next start does not preload it, every model list sent to the coordinator
/// leaves it out while it is not resident, and a network request for it is
/// refused as busy before acceptance. The owner's own local requests are never
/// refused.
///
/// Each one ends at its expiry, never more than `maximumSeconds` ahead: an entry
/// further ahead (a clock jump, a hand edit) counts as expired. It applies only
/// under saved consent while Autopilot is not paused, and never to a model the
/// operator pinned, set as the `model` pin or listed in `preload_models`.
public struct AutopilotExclusions: Codable, Sendable, Equatable {
    public static let currentSchema = 1
    /// The longest an exclusion lasts, as `hold_seconds`.
    public static let maximumSeconds = 86_400

    public var schema: Int
    /// Model id to the Unix milliseconds at which its exclusion ends.
    public var expiresAtMs: [String: Int64]

    public init(schema: Int = AutopilotExclusions.currentSchema, expiresAtMs: [String: Int64] = [:]) {
        self.schema = schema
        self.expiresAtMs = expiresAtMs
    }

    enum CodingKeys: String, CodingKey {
        case schema, expiresAtMs = "expires_at_ms"
    }

    /// Unexpired entries no more than `maximumSeconds` ahead of `nowMs`.
    public func active(nowMs: Int64) -> [String: Int64] {
        let limit = nowMs.addingReportingOverflow(Int64(Self.maximumSeconds) * 1_000).partialValue
        return expiresAtMs.filter { $0.value > nowMs && $0.value <= limit }
    }

    public func excludes(_ id: String, nowMs: Int64) -> Bool {
        active(nowMs: nowMs)[id] != nil
    }

    /// Records `seconds`, clamped to `0...maximumSeconds`, for each id; zero
    /// records none. Inactive entries are dropped on the way.
    public mutating func record(_ ids: [String], seconds: Int, nowMs: Int64) {
        let clamped = min(max(seconds, 0), Self.maximumSeconds)
        expiresAtMs = active(nowMs: nowMs)
        guard clamped > 0 else { return }
        let until = nowMs.addingReportingOverflow(Int64(clamped) * 1_000).partialValue
        for id in ids where !id.isEmpty { expiresAtMs[id] = until }
    }

    public mutating func remove(_ ids: some Sequence<String>) {
        for id in ids { expiresAtMs.removeValue(forKey: id) }
    }

    public mutating func clear() { expiresAtMs = [:] }
}

/// `~/.darkbloom/autopilot-exclusions.json`, beside `loaded-models.json`
/// (`LoadedModelsStore`). A file older providers never read. ONE writer
/// discipline: every change is a read-modify-write under an exclusive lock
/// (`update`), by the daemon and the `clear-exclusion` command alike, so a
/// daemon write never brings back an entry the operator cleared. The file is
/// owner-only (0600), replaced atomically (a temp file, then a rename), and
/// never read or written through a symbolic link.
public enum AutopilotExclusionStore {
    public static func path() -> URL {
        LoadedModelsStore.path().deletingLastPathComponent().appendingPathComponent("autopilot-exclusions.json")
    }

    /// A missing file reads as none. An unreadable, corrupt, wrong-schema or
    /// symbolic-link file also reads as none, with `unreadable` set so the
    /// caller can log it (without ids).
    public static func read(from url: URL) -> (exclusions: AutopilotExclusions, unreadable: Bool) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return (AutopilotExclusions(), false)
        }
        guard attributes[.type] as? FileAttributeType != .typeSymbolicLink,
              let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(AutopilotExclusions.self, from: data),
              value.schema == AutopilotExclusions.currentSchema
        else { return (AutopilotExclusions(), true) }
        return (value, false)
    }

    /// Reads the file under the lock, applies `change`, drops inactive entries
    /// and writes the result back; returns what is on disk afterwards. Without
    /// the lock (it cannot be opened) nothing is written and the file's current
    /// content is returned.
    @discardableResult
    public static func update(at url: URL, nowMs: Int64, _ change: (inout AutopilotExclusions) -> Void) -> AutopilotExclusions {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = directory.appendingPathComponent(".autopilot-exclusions.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return read(from: url).exclusions }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return read(from: url).exclusions }
        defer { flock(fd, LOCK_UN) }
        var value = read(from: url).exclusions
        change(&value)
        value.expiresAtMs = value.active(nowMs: nowMs)
        guard write(value, to: url) else { return read(from: url).exclusions }
        return value
    }

    /// Atomic, owner-only; an empty set removes the file. Refuses a symbolic
    /// link at `url`. Callers hold the `update` lock.
    static func write(_ value: AutopilotExclusions, to url: URL) -> Bool {
        if (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
            == .typeSymbolicLink { return false }
        if value.expiresAtMs.isEmpty {
            return (try? FileManager.default.removeItem(at: url)) != nil
                || !FileManager.default.fileExists(atPath: url.path)
        }
        guard let data = try? JSONEncoder().encode(value) else { return false }
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".autopilot-exclusions.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return true
    }
}

/// The models every list sent to the coordinator leaves out: excluded and not
/// resident. Only the serving loop that `run()` started publishes it, so it
/// stays empty in any other process or test.
public enum AutopilotExclusionFilter {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hidden: Set<String> = []

    /// Tests only (nil: the published set).
    @TaskLocal static var hiddenForTesting: Set<String>?

    static func set(_ ids: Set<String>) { lock.withLock { hidden = ids } }

    static var current: Set<String> { hiddenForTesting ?? lock.withLock { hidden } }

    /// `models` less every hidden id.
    static func advertisable(_ models: [ModelInfo], hiding ids: Set<String> = current) -> [ModelInfo] {
        guard !ids.isEmpty else { return models }
        return models.filter { !ids.contains($0.id) }
    }
}
