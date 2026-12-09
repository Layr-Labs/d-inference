// Copyright © 2026 Eigen Labs.

import Foundation

/// P-A2 W2p (`DeadlineRateFloor`): this Mac's own last isolated prefill
/// reference per model build (the slot's calibration anchor, else its seeded
/// isolated average). Kept in memory and in ONE owner-only (0600) file in the
/// provider's own folder, beside the OOM marker. An update replaces only the
/// app bundle, its `bin/` links and the updater's own staging and recovery
/// entries there, so the file outlives restarts and updates; `unenroll`'s full
/// exit removes it. It holds numbers and the key's identity strings only,
/// never prompt data.
///
/// Read once per process. Written with one rename over the old file, at most
/// every `writeInterval` unless a reference moves by more than `writeChange`.
/// At most `maximumEntries`, newest kept. A file over `maximumFileBytes` or
/// malformed (logged without its content), a malformed entry, or one older than
/// `maximumAge` is ignored. Loading first removes this store's own temporary
/// files older than `staleTemporaryAge`, so a crash mid-write leaves none.
final class PrefillReferenceStore: @unchecked Sendable {
    static let fileName = "prefill_reference.json"
    static let fileVersion = 1
    static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    static let maximumEntries = 64
    static let writeInterval: TimeInterval = 10 * 60
    static let writeChange = 0.10
    /// 64 entries take about 16 KB; anything larger is not this store's file.
    static let maximumFileBytes = 64 * 1024
    static let staleTemporaryAge: TimeInterval = 10 * 60
    static let shared = PrefillReferenceStore(url: defaultURL())

    static func defaultURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        BuildEnvironment.current.installDirectory(home: home).appendingPathComponent(fileName)
    }

    struct Entry: Codable, Equatable {
        let identity: DeadlineRateFloor.Identity
        let tokensPerSecond: Double
        /// Seconds since 1970.
        let measuredAt: Double

        enum CodingKeys: String, CodingKey {
            case identity
            case tokensPerSecond = "tokens_per_second"
            case measuredAt = "measured_at"
        }
    }

    struct File: Codable {
        let version: Int
        let entries: [Entry]
    }

    private let lock = NSLock()
    private let url: URL?
    private let now: @Sendable () -> Date
    private var loaded = false
    private var entries: [DeadlineRateFloor.Identity: Entry] = [:]
    private var written: [DeadlineRateFloor.Identity: Double] = [:]
    private var lastWrite: Date?

    /// A nil `url` keeps references in memory only.
    init(url: URL?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.url = url
        self.now = now
    }

    func reference(for identity: DeadlineRateFloor.Identity) -> Double? {
        lock.withLock {
            loadOnce()
            guard let entry = entries[identity], Self.fresh(entry, now: now()) else { return nil }
            return entry.tokensPerSecond
        }
    }

    func remember(_ tokensPerSecond: Double, for identity: DeadlineRateFloor.Identity) {
        guard tokensPerSecond.isFinite, tokensPerSecond > 0 else { return }
        lock.withLock {
            loadOnce()
            let at = now()
            entries[identity] = Entry(identity: identity, tokensPerSecond: tokensPerSecond,
                measuredAt: at.timeIntervalSince1970)
            if entries.count > Self.maximumEntries {
                let newest = entries.values.sorted { $0.measuredAt > $1.measuredAt }
                    .prefix(Self.maximumEntries)
                entries = Dictionary(uniqueKeysWithValues: newest.map { ($0.identity, $0) })
            }
            let moved = written[identity].map { abs(tokensPerSecond - $0) > Self.writeChange * $0 } ?? true
            let due = lastWrite.map { at.timeIntervalSince($0) >= Self.writeInterval } ?? true
            guard moved || due, save() else { return }
            lastWrite = at
            written = entries.mapValues(\.tokensPerSecond)
        }
    }

    private func loadOnce() {
        guard !loaded else { return }
        loaded = true
        guard let url else { return }
        Self.removeStaleTemporaries(of: url, now: now())
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true,
            let size = values?.fileSize, size <= Self.maximumFileBytes,
            let data = try? Data(contentsOf: url), data.count <= Self.maximumFileBytes,
            let file = try? JSONDecoder().decode(File.self, from: data),
            file.version == Self.fileVersion
        else {
            DeadlineRateFloor.logger.warning("ignoring an unreadable prefill reference file")
            return
        }
        let at = now()
        for entry in file.entries where Self.valid(entry) && Self.fresh(entry, now: at) {
            if let kept = entries[entry.identity], kept.measuredAt >= entry.measuredAt { continue }
            entries[entry.identity] = entry
        }
        written = entries.mapValues(\.tokensPerSecond)
    }

    /// This store's own temporary names (`writeOwnerOnly`) beside `url`, older
    /// than `staleTemporaryAge`: left by a crash between create and rename.
    static func removeStaleTemporaries(of url: URL, now: Date) {
        let fm = FileManager.default
        let prefix = ".\(url.lastPathComponent)."
        guard let names = try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) else { return }
        for name in names where name.hasPrefix(prefix) {
            let entry = url.deletingLastPathComponent().appendingPathComponent(name)
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true, let modified = values?.contentModificationDate,
                now.timeIntervalSince(modified) > staleTemporaryAge else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    static func valid(_ entry: Entry) -> Bool {
        entry.tokensPerSecond.isFinite && entry.tokensPerSecond > 0 && entry.measuredAt.isFinite
    }

    static func fresh(_ entry: Entry, now: Date) -> Bool {
        let age = now.timeIntervalSince1970 - entry.measuredAt
        return age >= 0 && age <= maximumAge
    }

    private func save() -> Bool {
        guard let url else { return false }
        let file = File(version: Self.fileVersion,
            entries: entries.values.sorted { $0.measuredAt > $1.measuredAt })
        guard let data = try? JSONEncoder().encode(file) else { return false }
        return Self.writeOwnerOnly(data, to: url)
    }

    /// A new owner-only (0600) temporary file beside `url`, then one rename
    /// over it. Never follows or replaces a symbolic link or a non-file.
    static func writeOwnerOnly(_ data: Data, to url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        guard (try? FileManager.default.createDirectory(at: directory,
            withIntermediateDirectories: true)) != nil else { return false }
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
            values.isSymbolicLink == true || values.isRegularFile != true {
            return false
        }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return false }
        let written = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count <= 0 { return false }
                offset += count
            }
            return true
        }
        guard close(descriptor) == 0, written, rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            return false
        }
        return true
    }
}
