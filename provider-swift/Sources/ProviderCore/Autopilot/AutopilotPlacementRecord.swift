// Copyright © 2026 Eigen Labs.

import Foundation

/// Which resident models Autopilot placed, persisted beside `loaded-models.json`
/// (`ProviderLoop+AutopilotRelaunch`). `loaded-models.json` holds bare ids and
/// cannot tell a placement from a model the operator loaded; this record can.
/// A succeeded operation writes `placed`; the first start that finds no record
/// at all (the update from a release that never wrote one) writes `bridge`
/// for what it keeps. An entry vouches only for the residency it started: it
/// is dropped when the model unloads or its adoption ends.
public struct AutopilotPlacementRecord: Codable, Sendable, Equatable {
    public static let currentSchema = 1
    /// A bridge entry that no succeeded operation confirms within this many
    /// seconds of its start ends (`bridgeExpired`).
    public static let bridgeSeconds = 86_400

    public enum Origin: String, Codable, Sendable {
        case placed, bridge
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var origin: Origin
        /// Unix milliseconds: when the operation placed it, or when the bridge kept it.
        public var atMs: Int64

        public init(origin: Origin, atMs: Int64) {
            self.origin = origin
            self.atMs = atMs
        }

        enum CodingKeys: String, CodingKey {
            case origin, atMs = "at_ms"
        }
    }

    public var schema: Int
    public var placements: [String: Entry]

    public init(schema: Int = AutopilotPlacementRecord.currentSchema, placements: [String: Entry] = [:]) {
        self.schema = schema
        self.placements = placements
    }

    /// A bridge entry ends 24 h after its start, or at once if its start is
    /// in the future (a clock set back).
    public static func bridgeExpired(atMs: Int64, nowMs: Int64) -> Bool {
        atMs > nowMs || nowMs - atMs >= Int64(bridgeSeconds) * 1_000
    }
}

/// The record's file: owner-only (0600), replaced atomically (temp + rename),
/// never read or written through a symbolic link, and changed only by a
/// read-modify-write under an exclusive lock. Unlike the exclusion store it is
/// written even when empty: once a provider serves, the file exists, so a
/// missing file means a start that never wrote one.
public enum AutopilotPlacementStore {
    public static func path() -> URL {
        LoadedModelsStore.path().deletingLastPathComponent().appendingPathComponent("autopilot-placements.json")
    }

    /// `absent`: no file at all. `unreadable`: a file that is not a plain,
    /// readable record of this schema (read as empty, and never as absent).
    public static func read(from url: URL) -> (record: AutopilotPlacementRecord, absent: Bool, unreadable: Bool) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attributes else {
            return (AutopilotPlacementRecord(), !FileManager.default.fileExists(atPath: url.path)
                && (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil, false)
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(AutopilotPlacementRecord.self, from: data),
              record.schema == AutopilotPlacementRecord.currentSchema
        else { return (AutopilotPlacementRecord(), false, true) }
        return (record, false, false)
    }

    /// Reads the file under the lock, applies `change` and writes the result
    /// back; returns what is on disk afterwards. Without the lock nothing is
    /// written and the file's current content is returned.
    @discardableResult
    public static func update(at url: URL, _ change: (inout AutopilotPlacementRecord) -> Void) -> AutopilotPlacementRecord {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = directory.appendingPathComponent(".autopilot-placements.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return read(from: url).record }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return read(from: url).record }
        defer { flock(fd, LOCK_UN) }
        var value = read(from: url).record
        change(&value)
        guard write(value, to: url) else { return read(from: url).record }
        return value
    }

    /// Atomic and owner-only. Refuses a symbolic link at `url`. Callers hold
    /// the `update` lock.
    static func write(_ value: AutopilotPlacementRecord, to url: URL) -> Bool {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil { return false }
        guard let data = try? JSONEncoder().encode(value) else { return false }
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".autopilot-placements.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return true
    }
}
