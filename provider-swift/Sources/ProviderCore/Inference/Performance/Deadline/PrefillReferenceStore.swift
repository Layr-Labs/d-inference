// Copyright © 2026 Eigen Labs.

import Foundation

/// The own reference of `DeadlineRateFloor` (`floor`): this Mac's own last isolated prefill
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
        guard let data = Self.readRegularFile(at: url, limit: Self.maximumFileBytes),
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
        if let item = itemStatus(at: url), !isRegularFile(item) { return false }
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
        // Read the path afresh immediately before the rename: a link or any
        // non-file there is refused, never replaced. One put there in the
        // instant between this check and the rename would still be replaced;
        // rename never follows it, so its target is untouched.
        guard close(descriptor) == 0, written,
            itemStatus(at: url).map(isRegularFile) ?? true,
            rename(temporary.path, url.path) == 0 else {
            unlink(temporary.path)
            return false
        }
        return true
    }

    /// The item at `url` itself, never a link's target (`lstat`), read afresh
    /// on every call: `URL.resourceValues` caches its answers on the URL object,
    /// so a file replaced by a link after the first read would still look like
    /// the old file. Nil when nothing is there.
    static func itemStatus(at url: URL) -> stat? {
        var item = stat()
        return lstat(url.path, &item) == 0 ? item : nil
    }

    static func isRegularFile(_ item: stat) -> Bool { (item.st_mode & S_IFMT) == S_IFREG }

    /// The file at `url` through one descriptor: opened without following a
    /// link (`O_NOFOLLOW`), checked on that descriptor (`fstat`: a regular file
    /// of at most `limit` bytes) and read from it, so what is checked is what is
    /// read. Nil for a link, a non-file, a larger or an unreadable file.
    static func readRegularFile(at url: URL, limit: Int) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var item = stat()
        guard fstat(descriptor, &item) == 0, isRegularFile(item), item.st_size <= limit else { return nil }
        var data = Data(count: limit + 1)
        var total = 0
        let complete = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            while total < buffer.count {
                let count = read(descriptor, base + total, buffer.count - total)
                if count < 0 { return false }
                if count == 0 { return true }
                total += count
            }
            return true
        }
        guard complete, total <= limit else { return nil }
        return data.prefix(total)
    }
}
