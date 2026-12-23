// Copyright © 2026 Eigen Labs.

import Foundation

/// Bytes a DBK3 reader takes in order: a file, or one still held in memory.
protocol SSDByteSource: AnyObject {
    func readDrained(upToCount count: Int) throws -> Data?
    func offset() throws -> UInt64
    func seek(toOffset offset: UInt64) throws
}

extension FileHandle: SSDByteSource {}

/// What a store does with a checkpoint that has to leave the memory.
protocol SSDHeldFileOwner: AnyObject, Sendable {
    /// Write the file to disk or let it go, then remove it from the table.
    /// `closing`: the memory goes for good (unload, load, sleep), not just
    /// because room is needed. `end`: a write not finished by then is given up
    /// and the file stays held. Never runs on a request's path.
    func settleHeldFile(_ held: SSDHeldFiles.Held, closing: Bool, until end: ContinuousClock.Instant?)
    /// The bytes are gone already; only the index entry is left.
    func forgetHeldFile(tag16: Data)
}

/// New checkpoint files wait here, in memory, as the exact encrypted bytes the
/// file would hold. Most checkpoints are never read again and few are read for
/// the first time late, so a file reaches the disk only when it has been read
/// and memory runs short (`SSDHybridCheckpointStore+Held`). Lookups, delta
/// chains and the coordinator see an ordinary file: the path resolves here
/// first (`SSDBlockStore.indexedBlockFileStatus`, `SSDBlockChunkCursor`).
///
/// The table never takes memory a request needs. Every file is charged to the
/// process ledger, is admitted only while the ledger keeps `headroomBytes`
/// beyond it, and is dropped on a refused charge, on memory pressure, before a
/// model load, before sleep and at shutdown (`MemoryOnlyCheckpointPool` passes
/// those on). A dropped file is an ordinary miss.
final class SSDHeldFiles: @unchecked Sendable {
    /// The provider's table; its size follows the loaded models.
    static let shared = SSDHeldFiles()

    /// Which path is held, across tables: path checks know only the path.
    private final class Paths: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [String: (file: File, table: Unowned)] = [:]
        struct Unowned { weak var table: SSDHeldFiles? }

        func find(_ key: String) -> (file: File, table: SSDHeldFiles?)? {
            lock.withLock { held[key].map { ($0.file, $0.table.table) } }
        }
        func set(_ key: String, _ file: File, _ table: SSDHeldFiles) {
            lock.withLock { held[key] = (file, Unowned(table: table)) }
        }
        func clear(_ key: String, _ file: File) {
            lock.withLock { if held[key]?.file === file { held.removeValue(forKey: key) } }
        }
    }
    private static let paths = Paths()

    static func file(at url: URL) -> File? { paths.find(key(url))?.file }
    static func holds(_ url: URL) -> Bool { file(at: url) != nil }
    /// An unlink of this path: true when it was held.
    @discardableResult
    static func remove(_ url: URL) -> Bool {
        guard let found = paths.find(key(url)) else { return false }
        return found.table?.remove(url, ifHolding: found.file) ?? false
    }

    /// The immutable bytes; readers keep them alive past a removal.
    final class File: @unchecked Sendable {
        private(set) var pieces: [Data]
        /// The mapping the pieces are views of, whole.
        private(set) var memory: SSDHeldMemory?
        let bytes: Int
        let id: UInt64
        private let charge: ProcessHostBufferReservation?

        fileprivate init(pieces: [Data], memory: SSDHeldMemory?, id: UInt64, charge: ProcessHostBufferReservation?) {
            self.pieces = pieces
            self.memory = memory
            self.bytes = pieces.reduce(0) { $0 + $1.count }
            self.id = id
            self.charge = charge
        }

        deinit {
            pieces = []
            memory = nil
            charge?.closeAfterDroppingBuffers()
        }
    }

    struct Held {
        let url: URL
        let tag16: Data
        let file: File
        let createdAt: Int64
        let ttlSeconds: Int64
        let priority: SSDWritePriority
        /// A conversation: its next turn is expected.
        let continues: Bool
        fileprivate(set) var lastRead: Int64?
        fileprivate(set) var reads = 0
        fileprivate var lastUse: Int64
        fileprivate var order: UInt64

        /// Worth a write when room is needed: read lately, or new and to be continued.
        func isWanted(now: Int64) -> Bool {
            guard let since = lastRead ?? (continues ? createdAt : nil) else { return false }
            return now - since < SSDHeldFilesPolicy.warmSeconds
        }

        /// Worth a write before the memory goes for good, whatever its age.
        var outlivesMemory: Bool { lastRead != nil || continues }

        /// Leaves later: used later, or with a sign of reuse.
        fileprivate func leaves(before other: Held) -> Bool {
            (staysUntil, order) < (other.staysUntil, other.order)
        }
        private var staysUntil: Int64 {
            lastUse + (reads > 0 || priority != .unproven ? SSDHeldFilesPolicy.likelyReuseBonusSeconds : 0)
        }
        fileprivate weak var owner: (any SSDHeldFileOwner)?
    }

    /// Room and its ledger charge while a file's bytes are produced. Exactly
    /// one of `insert` and `cancel` settles it.
    struct Room {
        fileprivate let bytes: Int
        fileprivate let charge: ProcessHostBufferReservation?
    }

    struct Counts: Sendable, Equatable {
        var held = 0, heldBytes = 0, reads = 0
        var persisted = 0, persistedBytes = 0
        /// Bytes the disk took for these files and the time it needed, given-up writes included.
        var writtenBytes = 0, writeMilliseconds = 0
        var dropped = 0, droppedBytes = 0
        var released: [String: Int] = [:], releasedBytes = 0
        var expired = 0, noRoom = 0
    }

    private let lock = NSLock()
    private var files: [String: Held] = [:]
    private var usedBytes = 0
    private var reservedBytes = 0
    private var budget = 0
    private var clock: UInt64 = 0
    private var counts = Counts()
    private var sweeper: Task<Void, Never>?
    /// What the last settlements of a switch took of its limit, and when they ended.
    private var settled: (took: Duration, at: ContinuousClock.Instant)?
    private weak var ledger: GlobalKVCacheBudget?

    // MARK: - Size

    var budgetBytes: Int { lock.withLock { budget } }
    var bytesInUse: Int { lock.withLock { usedBytes } }
    /// Whether new checkpoints can wait on this Mac at all.
    var isActive: Bool { budgetBytes > 0 }
    var snapshot: (counts: Counts, files: Int, bytes: Int, budget: Int) {
        lock.withLock { (counts, files.count, usedBytes, budget) }
    }

    /// With a smaller budget (another model was loaded) the excess leaves off
    /// the caller's path, what was used or will be continued to its file.
    /// Requests can take its memory meanwhile, as always.
    @discardableResult
    func setBudget(_ bytes: Int) -> Task<Void, Never>? {
        let shrinks = lock.withLock { () -> Bool in
            budget = max(0, bytes)
            return usedBytes > budget
        }
        guard shrinks else { return nil }
        return Task.detached(priority: .utility) { [self] in
            var tried: Set<UInt64> = []
            while let victim = lock.withLock({ usedBytes > budget ? firstToLeave(except: tried) : nil }) {
                tried.insert(victim.file.id)
                settle(victim, closing: true)
            }
        }
    }

    private func firstToLeave(except tried: Set<UInt64>, where mayLeave: (Held) -> Bool = { _ in true }) -> Held? {
        files.values.filter { !tried.contains($0.file.id) && mayLeave($0) }.min { $0.leaves(before: $1) }
    }

    private func settle(_ held: Held, closing: Bool) {
        if let owner = held.owner { owner.settleHeldFile(held, closing: closing, until: nil) } else { remove(held.url, ifHolding: held.file) }
    }

    /// What the files may use now: the budget, or less while requests need the
    /// memory. The waiting files' own memory counts, for they make room.
    private func limitBytes(ledger: GlobalKVCacheBudget?) -> Int {
        let (budget, used) = lock.withLock { (budget, usedBytes + reservedBytes) }
        guard let ledger, budget > 0 else { return budget }
        let remaining = Int(clamping: ledger.processLedger.snapshot().remainingBytes)
        let free = remaining - Int(clamping: SSDHeldFilesPolicy.headroomBytes(budget: budget))
        return min(budget, max(0, free > Int.max - used ? .max : used + free))
    }

    /// Whether a file of `bytes` may wait here: at most half of what the files
    /// may use now.
    func accepts(bytes: Int, ledger: GlobalKVCacheBudget?) -> Bool {
        bytes > 0 && bytes <= limitBytes(ledger: ledger) / 2
    }

    /// Settles the least recently used files until `bytes` fit. Nil when files
    /// in use, or another writer, keep it from fitting, or when it would only
    /// fit once running requests are done: a long prompt takes most of the
    /// memory for seconds, and files that are still wanted don't go to disk for
    /// that. Requests can take their memory all the same (`release`).
    func makeRoom(bytes: Int, now: Int64, ledger: GlobalKVCacheBudget?) -> Room? {
        let limit = limitBytes(ledger: ledger)
        guard bytes > 0, bytes <= limit / 2 else { return refuseRoom() }
        enum Step { case fits, settle(Held), stuck }
        var tried: Set<UInt64> = []
        search: while true {
            let step = lock.withLock { () -> Step in
                let after = usedBytes + reservedBytes + bytes
                guard after > min(limit, budget) else {
                    reservedBytes += bytes
                    return .fits
                }
                let victim = after > budget ? firstToLeave(except: tried)
                    : firstToLeave(except: tried) { !$0.isWanted(now: now) }
                return victim.map(Step.settle) ?? .stuck
            }
            switch step {
            case .fits: break search
            case .stuck: return refuseRoom()
            case .settle(let victim):
                tried.insert(victim.file.id)
                settle(victim, closing: false)
            }
        }
        guard let ledger else { return Room(bytes: bytes, charge: nil) }
        guard let charge = ledger.reserveHostBuffers(bytes: UInt64(bytes)) else {
            lock.withLock { reservedBytes -= bytes }
            return refuseRoom()
        }
        return Room(bytes: bytes, charge: charge)
    }

    private func refuseRoom() -> Room? {
        lock.withLock { counts.noRoom += 1 }
        return nil
    }

    func cancel(_ room: Room) {
        lock.withLock { reservedBytes -= room.bytes }
        room.charge?.closeAfterDroppingBuffers()
    }

    // MARK: - Files

    @discardableResult
    func insert(_ pieces: [Data], memory: SSDHeldMemory? = nil, url: URL, tag16: Data, now: Int64, ttlSeconds: Int64, priority: SSDWritePriority,
                continues: Bool, owner: any SSDHeldFileOwner, room: Room, ledger: GlobalKVCacheBudget?) -> File {
        // A compressed file is smaller than its reservation: keep only its own charge.
        let bytes = pieces.reduce(0) { $0 + $1.count }
        var charge = room.charge
        if let first = charge, bytes < room.bytes, let exact = ledger?.reserveHostBuffers(bytes: UInt64(max(1, bytes))) {
            first.closeAfterDroppingBuffers()
            charge = exact
        }
        var replaced: Held?
        defer { withExtendedLifetime(replaced) {} }
        return lock.withLock {
            clock &+= 1
            let file = File(pieces: pieces, memory: memory, id: clock, charge: charge)
            reservedBytes -= room.bytes
            if let old = files[Self.key(url)] { replaced = old; removeLocked(old, as: .replaced) }
            Self.paths.set(Self.key(url), file, self)
            files[Self.key(url)] = Held(url: url, tag16: tag16, file: file, createdAt: now, ttlSeconds: ttlSeconds,
                                        priority: priority, continues: continues, lastUse: now, order: clock, owner: owner)
            usedBytes += file.bytes
            counts.held += 1
            counts.heldBytes += file.bytes
            self.ledger = ledger
            if sweeper == nil { sweeper = makeSweeper() }
            return file
        }
    }

    /// Runs while any file waits, so memory goes back without traffic, too.
    private func makeSweeper() -> Task<Void, Never> {
        Task.detached(priority: .high) { [weak self] in
            var wait = SSDHeldFilesPolicy.longestLook, expires = ContinuousClock.now + .seconds(30)
            while !Task.isCancelled {
                try? await Task.sleep(for: wait)
                guard let self else { return }
                if let ledger = lock.withLock({ self.ledger }) { wait = yieldToOtherPrograms(ledger: ledger) }
                guard ContinuousClock.now >= expires else { continue }
                expires = .now + .seconds(30)
                expire(now: Int64(Date().timeIntervalSince1970))
                let idle = lock.withLock { () -> Bool in
                    guard files.isEmpty else { return false }
                    sweeper = nil
                    return true
                }
                if idle { return }
            }
        }
    }

    /// A restore read these files, a delta's parents first. The chain stays
    /// together: a parent never leaves before its child.
    func recordRead(_ urls: [URL], now: Int64) {
        lock.withLock {
            for url in urls.reversed() {
                clock &+= 1
                guard var held = files[Self.key(url)] else { continue }
                held.order = clock
                held.lastUse = now
                held.lastRead = now
                held.reads += 1
                counts.reads += 1
                files[Self.key(url)] = held
            }
        }
    }

    /// Keeps a new delta's parents as recent as the delta itself.
    func touch(_ urls: [URL], now: Int64) {
        lock.withLock {
            for url in urls.reversed() {
                clock &+= 1
                files[Self.key(url)]?.order = clock
                files[Self.key(url)]?.lastUse = now
            }
        }
    }

    enum Removal: Equatable { case persisted, dropped, expired, released(String), replaced }

    /// `ifHolding` leaves a newer file under the same name alone.
    @discardableResult
    func remove(_ url: URL, ifHolding file: File? = nil, as removal: Removal = .dropped) -> Bool {
        let removed = lock.withLock { () -> Held? in
            guard let held = files[Self.key(url)], file == nil || held.file === file else { return nil }
            removeLocked(held, as: removal)
            return held
        }
        return removed != nil
    }

    /// How fast the disk took a waiting file, for its real rate in the metrics.
    func recordWrite(bytes: Int, took: Duration) {
        lock.withLock {
            counts.writtenBytes += bytes
            counts.writeMilliseconds += Int(took / .milliseconds(1))
        }
    }

    private func removeLocked(_ held: Held, as removal: Removal) {
        files.removeValue(forKey: Self.key(held.url))
        Self.paths.clear(Self.key(held.url), held.file)
        usedBytes -= held.file.bytes
        switch removal {
        case .persisted: counts.persisted += 1; counts.persistedBytes += held.file.bytes
        case .dropped: counts.dropped += 1; counts.droppedBytes += held.file.bytes
        case .expired: counts.expired += 1
        case .released(let reason): counts.released[reason, default: 0] += 1; counts.releasedBytes += held.file.bytes
        case .replaced: break
        }
    }

    // MARK: - Release

    /// Other programs' memory comes out of the waiting files, long before macOS
    /// has to compress or swap for them or this process gives up anything else
    /// (`OOMContainmentPolicy`, which takes all of them at once). They are the
    /// cause when macOS has less available than this process may still use; its
    /// own requests take what they need themselves (`release`), so for them the
    /// files give way only once half of the free part is gone, too. Nothing
    /// is written for it: a program can take memory several times faster than a
    /// disk takes files. Returns how long the next look can wait.
    @discardableResult
    func yieldToOtherPrograms(ledger: GlobalKVCacheBudget) -> Duration {
        let sample = ledger.processLedger.snapshot(), (waiting, budget) = lock.withLock { (UInt64(usedBytes), budget) }
        let (used, overflow) = sample.usage.activeBytes.addingReportingOverflow(sample.usage.cacheBytes)
        let own = overflow || used > sample.policy.capBytes ? 0 : sample.policy.capBytes - used
        // The ledger's figure can be a second old and counts the waiting files as available.
        let usual = sample.usage.systemAvailableBytes
        let free = ledger.currentSystemAvailable() ?? usual - min(usual, waiting)
        let wanted = SSDHeldFilesPolicy.headroomBytes(budget: budget)
        guard free < wanted else { return SSDHeldFilesPolicy.nextLook(spare: free - wanted) }
        let (sum, beyond) = free.addingReportingOverflow(waiting)
        let taken = min(own - min(own, beyond ? .max : sum), wanted - free)
        let missing = max(taken, wanted / 2 - min(free, wanted / 2))
        if waiting > 0, missing > 0 { release(bytes: Int(clamping: missing), reason: "programs") }
        return SSDHeldFilesPolicy.nextLook(spare: 0)
    }

    /// Frees `bytes` at once, without a write: a request or the system needs them.
    @discardableResult
    func release(bytes: Int, reason: String = "shortfall") -> Bool {
        let before = bytesInUse
        release(downTo: max(0, before - max(0, bytes)), reason: reason)
        return before >= bytes
    }

    func releaseAll(reason: String = "pressure") { release(downTo: 0, reason: reason) }

    /// Before the memory goes for a reason that can wait: writes what was used
    /// or will be continued, the last used first, for at most `limit`, in the
    /// middle of a file too. The rest stays held. A switch settles before its
    /// unload and before its load: both share one limit.
    func settleWanted(owner: (any SSDHeldFileOwner)? = nil, within limit: Duration) {
        let start = ContinuousClock.now
        let took = lock.withLock { () -> Duration in
            guard let settled, settled.at.duration(to: start) < SSDHeldFilesPolicy.settlementsShareLimit else { return .zero }
            return settled.took
        }
        let end = start + max(.zero, limit - took)
        defer { lock.withLock { settled = (took + start.duration(to: .now), .now) } }
        var wanted = lock.withLock {
            files.values.filter { (owner == nil || $0.owner === owner) && $0.outlivesMemory }
        }.sorted { $0.leaves(before: $1) }
        // Taken off the list one by one: a written file's memory goes back at once.
        while let held = wanted.popLast(), ContinuousClock.now < end {
            held.owner?.settleHeldFile(held, closing: true, until: end)
        }
    }

    private func release(downTo target: Int, reason: String) {
        take(as: .released(reason)) { files, used in
            var used = used, taken: [Held] = []
            for held in files.sorted(by: { $0.leaves(before: $1) }) {
                guard used > target else { break }
                used -= held.file.bytes
                taken.append(held)
            }
            return taken
        }
    }

    func releaseAll(owner: any SSDHeldFileOwner) {
        take(as: .released("unload")) { files, _ in files.filter { $0.owner === owner } }
    }

    /// Lets go of files nobody read in time, and of read ones and those to be
    /// continued once their TTL has passed since.
    func expire(now: Int64) {
        take(as: .expired) { files, _ in
            files.filter { held in
                let ttl = held.ttlSeconds > 0 ? held.ttlSeconds : Int64.max
                guard let lastRead = held.lastRead else {
                    return now - held.createdAt >= (held.continues ? ttl : min(ttl, SSDHeldFilesPolicy.unreadSeconds))
                }
                return now - lastRead >= ttl
            }
        }
    }

    private struct Notice: Sendable {
        let tag16: Data
        weak var owner: (any SSDHeldFileOwner)?
    }

    /// The bytes and their charges are gone when this returns, readers aside.
    private func take(as removal: Removal, _ choose: ([Held], Int) -> [Held]) {
        // Freeing gigabytes takes a while: only the table's entries go under
        // the lock, which a request's admission may be waiting for.
        var chosen = lock.withLock { () -> [Held] in
            let chosen = choose(Array(files.values), usedBytes)
            chosen.forEach { removeLocked($0, as: removal) }
            return chosen
        }
        guard !chosen.isEmpty else { return }
        let notices = chosen.map { Notice(tag16: $0.tag16, owner: $0.owner) }
        chosen.removeAll()
        // The caller may be a request's charge or the engine: tell the stores off its path.
        Task.detached(priority: .utility) {
            for notice in notices { notice.owner?.forgetHeldFile(tag16: notice.tag16) }
        }
    }

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    // MARK: - Metrics

    var prometheusMetrics: String {
        let (counts, files, bytes, budget) = snapshot
        func line(_ name: String, _ type: String, _ help: String, _ rows: [(String, Int)]) -> String {
            "# HELP darkbloom_ssd_held_\(name) \(help)\n# TYPE darkbloom_ssd_held_\(name) \(type)\n"
                + rows.map { "darkbloom_ssd_held_\(name)\($0.0) \($0.1)\n" }.joined()
        }
        return line("files", "gauge", "Checkpoint files waiting in memory.", [("", files)])
            + line("bytes", "gauge", "Bytes of checkpoint files waiting in memory.", [("", bytes)])
            + line("budget_bytes", "gauge", "Memory these files may use at most.", [("", budget)])
            + line("files_total", "counter", "Checkpoint files that waited in memory, by what became of them.", [
                ("{event=\"held\"}", counts.held), ("{event=\"read\"}", counts.reads),
                ("{event=\"persisted\"}", counts.persisted), ("{event=\"dropped\"}", counts.dropped),
                ("{event=\"expired\"}", counts.expired),
                ("{event=\"released\"}", counts.released.values.reduce(0, +)),
                ("{event=\"no_room\"}", counts.noRoom),
            ])
            + line("released_files_total", "counter", "Waiting files let go because their memory was needed.",
                   ["load", "sleep", "pressure", "programs", "shortfall", "unload", "shutdown"].map {
                       ("{reason=\"\($0)\"}", counts.released[$0] ?? 0)
                   })
            + line("bytes_total", "counter", "Bytes of those files.", [
                ("{event=\"held\"}", counts.heldBytes), ("{event=\"persisted\"}", counts.persistedBytes),
                ("{event=\"dropped\"}", counts.droppedBytes), ("{event=\"released\"}", counts.releasedBytes),
            ])
            + line("disk_bytes_total", "counter", "Bytes the disk has taken for these files.", [("", counts.writtenBytes)])
            + line("disk_milliseconds_total", "counter", "Time the disk needed for them.", [("", counts.writeMilliseconds)])
    }
}

/// Reads a held file like an open one, chunk by chunk and without a copy.
final class SSDHeldFileReader: SSDByteSource {
    let file: SSDHeldFiles.File
    private var piece = 0
    private var within = 0
    private var position = 0

    init(file: SSDHeldFiles.File) { self.file = file }

    func offset() -> UInt64 { UInt64(position) }

    func seek(toOffset offset: UInt64) {
        position = min(file.bytes, Int(clamping: offset))
        (piece, within) = (0, position)
        while piece < file.pieces.count, within >= file.pieces[piece].count {
            within -= file.pieces[piece].count
            piece += 1
        }
    }

    func readDrained(upToCount count: Int) -> Data? {
        while piece < file.pieces.count, within == file.pieces[piece].count { (piece, within) = (piece + 1, 0) }
        guard count > 0, piece < file.pieces.count else { return nil }
        let data = file.pieces[piece]
        let taken = min(count, data.count - within)
        defer { within += taken; position += taken }
        return taken == data.count ? data : data.subdata(in: within..<within + taken)
    }
}
