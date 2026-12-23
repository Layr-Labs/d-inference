import CryptoKit
import Foundation
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// `DARKBLOOM_PREFIX_CACHE_SSD_HOLD_NEW`: a new checkpoint waits in memory and
/// reaches the disk only if it was read and memory runs short.
@Suite("Checkpoints waiting in memory", .serialized)
struct SSDHeldFilesTests {
    typealias Delta = SSDCheckpointDeltaTests

    private func table(_ bytes: Int = 1 << 20) -> SSDHeldFiles {
        let held = SSDHeldFiles()
        held.setBudget(bytes)
        return held
    }

    /// A prompt whose beginning the fleet shares: admitted, but no next turn is
    /// expected. Without a hint a prompt is this Mac's own.
    private func single(_ store: SSDHybridCheckpointStore, _ id: Int) {
        store.registerDonationDemand(.init(repeatedPrefixTokens: 1_024), requestID: .init(UInt64(id)))
    }

    private func onDisk(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func stage(_ f: SSDHybridCheckpointTestFixture, _ store: SSDHybridCheckpointStore, id: UInt64) async -> Int {
        let result = await store.stage(requestID: .init(id), request: f.request(),
                                       reserveReadScratch: f.reserveReadScratch, makeImportPlan: f.plan)
        store.completeStaging(requestID: .init(id))
        guard case .staged(let tokens, _, _) = result.disposition else { return 0 }
        return tokens
    }

    @Test("a new checkpoint is announced and restored exactly, without a write")
    func heldCheckpointRestoresWithoutAWrite() async throws {
        for compressed in [false, true] {
            let f = try SSDHybridCheckpointTestFixture()
            defer { f.remove() }
            let held = table()
            // One byte a day: nothing could be written.
            let store = try f.makeStore(losslessCompression: compressed, maxWriteBytesPerDay: 1, heldFiles: held)
            #expect(try await Delta.turn(f, store, id: 1, restores: nil, donates: 256) == [256])
            #expect(!onDisk(f.file(store)))
            #expect(SSDHeldFiles.holds(f.file(store)))
            try Delta.expectExact(f, store, position: 256, files: 1)
            #expect(await stage(f, store, id: 2) == 256)
            #expect(store.stats().filesWritten == 0 && store.stats().bytesWritten == 0)
            #expect(store.stats().corruptDropped == 0)
            #expect(held.snapshot.counts.reads == 1)
            await store.closeAndWait()
            #expect(held.bytesInUse == 0, "a closed store keeps no memory")
            #expect(await f.budget.outstandingReservedBytes() == 0)
        }
    }

    @Test("when memory runs short a read checkpoint goes to disk byte for byte, an unread one is let go")
    func onlyReadFilesArePersisted() async throws {
        for read in [true, false] {
            let f = try SSDHybridCheckpointTestFixture()
            defer { f.remove() }
            let probe = try f.makeStore()
            _ = try await Delta.turn(f, probe, id: 1, restores: nil, donates: 256)
            let size = try #require(probe.index.fileBytes(tags16: probe.index.allTags()[...])?.first)
            await probe.closeAndWait()
            try FileManager.default.removeItem(at: f.file(probe))

            let held = table(size * 5 / 2)
            let store = try f.makeStore(heldFiles: held)
            single(store, 1)
            #expect(try await Delta.turn(f, store, id: 1, restores: nil, donates: 256) == [256])
            let first = f.file(store), firstBytes = try #require(SSDHeldFiles.file(at: first)).pieces.reduce(Data(), +)
            if read { #expect(await stage(f, store, id: 2) == 256) }
            let tokens = f.tokens
            for other in 0..<2 {
                f.tokens = tokens.map { $0 + 40 + other }
                #expect(try await Delta.turn(f, store, id: 10 + other, restores: nil, donates: 256) == [256])
            }
            f.tokens = tokens
            #expect(!SSDHeldFiles.holds(first))
            #expect(onDisk(first) == read)
            if read { #expect(try Data(contentsOf: first) == firstBytes) }
            #expect(await stage(f, store, id: 20) == (read ? 256 : 0))
            #expect(store.stats().filesWritten == (read ? 1 : 0))
            #expect(store.stats().corruptDropped == 0)
            #expect(held.snapshot.counts.persisted == (read ? 1 : 0))
            await store.closeAndWait()
            #expect(await f.budget.outstandingReservedBytes() == 0)
        }
    }

    @Test("a conversation's deltas restore exactly while they wait and after their root went to disk")
    func deltaChain() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 1_025)
        defer { f.remove() }
        let held = table(1 << 30)
        let store = try f.makeStore(incrementalCheckpoints: true, heldFiles: held)
        for id in 1...2 { single(store, id) }
        #expect(try await Delta.turn(f, store, id: 1, restores: nil, donates: 256) == [256])
        #expect(try await Delta.turn(f, store, id: 2, restores: 256, donates: 512) == [512])
        try Delta.expectExact(f, store, position: 512, files: 2)
        #expect(!onDisk(f.file(store)) && !onDisk(f.file(store, position: 512)))
        // The root was read: shrinking to the child alone would drop it unwritten,
        // so ask for room instead, as a new checkpoint does.
        let root = try #require(SSDHeldFiles.file(at: f.file(store)))
        held.setBudget(held.bytesInUse)
        let room = try #require(held.makeRoom(bytes: held.bytesInUse / 2, now: 0, ledger: nil))
        held.cancel(room)
        #expect(!SSDHeldFiles.holds(f.file(store, position: 512)), "the unread child leaves before its parent")
        _ = root
        await store.closeAndWait()
    }

    @Test("memory taken back is an ordinary miss, and the next prompt saves again")
    func releasedFilesAreMisses() async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table()
        let pool = MemoryOnlyCheckpointPool()
        pool.heldFiles = held
        let store = try f.makeStore(heldFiles: held)
        #expect(try await Delta.turn(f, store, id: 1, restores: nil, donates: 256) == [256])
        #expect(pool.bytesInUse == UInt64(held.bytesInUse) && held.bytesInUse > 0)
        #expect(pool.release(bytes: 1, reason: .shortfall))
        #expect(held.bytesInUse == 0)
        #expect(await stage(f, store, id: 2) == 0)
        #expect(store.index.count == 0)
        #expect(store.stats().corruptDropped == 0)
        #expect(try await Delta.turn(f, store, id: 3, restores: nil, donates: 256) == [256])
        #expect(await stage(f, store, id: 4) == 256)
        pool.releaseAll(reason: .pressure)
        #expect(await stage(f, store, id: 5) == 0)
        #expect(store.stats().filesWritten == 0)
        await store.closeAndWait()
    }

    /// The files of a store, on disk and in memory.
    private func files(_ f: SSDHybridCheckpointTestFixture) -> [String] {
        (FileManager.default.enumerator(at: f.root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .map(\.path).filter { $0.contains(".dbk3") }
    }

    @Test("a memory_only request's checkpoint never waits here and never reaches the disk, reused or not", arguments: [true, false])
    func memoryOnlyRequestsStayApart(tierAttached: Bool) async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table()
        let pool = MemoryOnlyCheckpointPool()
        pool.setBudget(1 << 30)
        pool.heldFiles = held
        let tier = MemoryOnlyCheckpointTier(
            config: .init(identity: f.identity, backendLayout: f.backendLayout, minEffectiveTokens: 256),
            kvBudget: nil, pool: pool, wire: { _, _ in 0 })
        let store = try f.makeStore(memoryOnlyTier: tierAttached ? tier : nil, heldFiles: held)
        func marked(_ id: UInt64) -> UInt64 { id | MemoryOnlyReceipt.bit }
        for id in [marked(1), marked(2)] {
            store.registerDonationDemand(.init(repeatedPrefixTokens: 256, expectsFollowUp: true), requestID: .init(id))
            #expect(try await f.donate(store, receipt: id).isEmpty)
            #expect(held.bytesInUse == 0 && held.snapshot.counts.held == 0)
            _ = await stage(f, store, id: marked(id + 10))
        }
        // An ordinary request for the same prompt finds nothing of it, and memory
        // pressure has nothing of it to write.
        #expect(await stage(f, store, id: 5) == 0)
        held.makeRoom(bytes: held.budgetBytes / 2, now: 0, ledger: nil).map(held.cancel)
        #expect(files(f).isEmpty)
        #expect(store.stats().filesWritten == 0 && store.index.count == 0)
        // An ordinary request's own checkpoint does wait.
        single(store, 6)
        #expect(try await f.donate(store, receipt: 6) == [256])
        #expect(held.snapshot.counts.held == 1)
        #expect(files(f).isEmpty)
        await store.closeAndWait()
        #expect(files(f).isEmpty)
    }

    @Test("without memory every admitted checkpoint is written at once, as with the switch off", arguments: [0, 1])
    func withoutMemoryTheOldRuleStays(budget: Int) async throws {
        var written: [[Int]] = []
        for held in [nil, table(budget)] {
            let f = try SSDHybridCheckpointTestFixture(tokenCount: 1_025)
            defer { f.remove() }
            let store = try f.makeStore(heldFiles: held)
            var saved: [Int] = []
            store.registerDonationDemand(.init(repeatedPrefixTokens: 256), requestID: .init(1))
            saved += try await f.donate(store, receipt: 1, position: 768)
            store.registerDonationDemand(.init(repeatedPrefixTokens: 0), requestID: .init(2))
            saved += try await f.donate(store, receipt: 2, position: 512)
            store.registerDonationDemand(.init(repeatedPrefixTokens: 0, expectsFollowUp: true), requestID: .init(3))
            saved += try await f.donate(store, receipt: 3, position: 1_024)
            #expect(store.stats().filesWritten == saved.count)
            #expect(files(f).count == saved.count)
            written.append(saved)
            await store.closeAndWait()
        }
        #expect(written[0] == [768, 1_024])
        #expect(written[1] == written[0])
    }

    @Test("the table answers at once while gigabytes are given back")
    func releaseDoesNotHoldTheLock() async throws {
        let held = table(1 << 30)
        final class Owner: SSDHeldFileOwner, @unchecked Sendable {
            func settleHeldFile(_ held: SSDHeldFiles.Held, closing: Bool, until end: ContinuousClock.Instant?) {}
            func forgetHeldFile(tag16: Data) {}
        }
        let owner = Owner()
        for index in 0..<96 {
            let room = try #require(held.makeRoom(bytes: 8 << 20, now: 0, ledger: nil))
            held.insert([Data(repeating: UInt8(index), count: 8 << 20)],
                url: URL(fileURLWithPath: "/tmp/held-lock-\(index)"), tag16: Data([UInt8(index)]), now: 0,
                ttlSeconds: 60, priority: .unproven, continues: false, owner: owner, room: room, ledger: nil)
        }
        let release = Task.detached { held.releaseAll() }
        var slowest = Duration.zero
        while held.bytesInUse > 0 {
            let started = ContinuousClock.now
            _ = held.bytesInUse
            slowest = max(slowest, started.duration(to: .now))
        }
        await release.value
        #expect(slowest < .milliseconds(20))
        #expect(held.snapshot.files == 0)
    }

    @Test("a conversation's unread checkpoint is written rather than lost")
    func followUpSurvivesPressure() async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table()
        let store = try f.makeStore(heldFiles: held)
        store.registerDonationDemand(.init(repeatedPrefixTokens: 0, expectsFollowUp: true), requestID: .init(1))
        #expect(try await f.donate(store, receipt: 1) == [256])
        #expect(!onDisk(f.file(store)))
        held.setBudget(held.bytesInUse * 2)
        let bytes = held.bytesInUse
        let first = try #require(held.makeRoom(bytes: bytes, now: 0, ledger: nil))
        let second = held.makeRoom(bytes: bytes, now: 0, ledger: nil)
        #expect(onDisk(f.file(store)))
        held.cancel(first)
        second.map(held.cancel)
        #expect(await stage(f, store, id: 2) == 256)
        await store.closeAndWait()
    }

    @Test("nobody's files leave after their time, read ones after their TTL")
    func expiry() async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table()
        let store = try f.makeStore(heldFiles: held)
        single(store, 10)
        #expect(try await f.donate(store) == [256])
        let now = Int64(Date().timeIntervalSince1970)
        held.expire(now: now + SSDHeldFilesPolicy.unreadSeconds - 5)
        #expect(held.bytesInUse > 0)
        #expect(await stage(f, store, id: 2) == 256)
        held.expire(now: now + SSDHeldFilesPolicy.unreadSeconds + 5)
        #expect(held.bytesInUse > 0, "a read file stays for its TTL")
        held.expire(now: now + 3_700)
        #expect(held.bytesInUse == 0)
        #expect(await stage(f, store, id: 3) == 0)
        await store.closeAndWait()
    }

    @Test("requests keep their headroom, and one file never takes more than half")
    func admission() {
        let held = table(1_000)
        #expect(held.accepts(bytes: 500, ledger: nil))
        #expect(!held.accepts(bytes: 501, ledger: nil))
        #expect(!table(0).accepts(bytes: 1, ledger: nil))
        let tight = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0, memorySnapshot: {
            .init(total: 1 << 20, active: 900_000, cache: 0, systemAvailable: 1 << 20)
        })
        let wide = table(1 << 20)
        #expect(!wide.accepts(bytes: 4_096, ledger: tight))
        #expect(wide.makeRoom(bytes: 4_096, now: 0, ledger: tight) == nil)
        #expect(wide.snapshot.counts.noRoom == 1)
    }

    /// Lets a file go when it has to leave, without a store.
    private final class DroppingOwner: SSDHeldFileOwner, @unchecked Sendable {
        let held: SSDHeldFiles, id = UUID().uuidString
        var settled: [Int] = [], pause: Duration = .zero
        init(_ held: SSDHeldFiles) { self.held = held }
        func settleHeldFile(_ file: SSDHeldFiles.Held, closing: Bool, until end: ContinuousClock.Instant?) {
            settled.append(Int(file.tag16[0]))
            Thread.sleep(forTimeInterval: Double(pause.components.attoseconds) / 1e18)
            held.remove(file.url, ifHolding: file.file)
        }
        func forgetHeldFile(tag16: Data) {}
        func url(_ index: Int) -> URL { URL(fileURLWithPath: "/tmp/held-\(id)-\(index)") }
        func add(_ index: Int, bytes: Int, ledger: GlobalKVCacheBudget? = nil, continues: Bool = false) -> Bool {
            guard let room = held.makeRoom(bytes: bytes, now: Int64(index), ledger: ledger) else { return false }
            held.insert([Data(repeating: UInt8(index), count: bytes)], url: url(index), tag16: Data([UInt8(index)]),
                        now: Int64(index), ttlSeconds: 60, priority: .unproven, continues: continues, owner: self, room: room, ledger: ledger)
            return true
        }
    }

    @Test("waiting files count once where macOS is the tighter limit, and not at all for a model load")
    func waitingFilesCountOnce() async throws {
        let mib = 1 << 20, half: UInt64 = 20 << 30
        let held = table(20 * mib), pool = MemoryOnlyCheckpointPool()
        pool.heldFiles = held
        // The cap leaves 31 MiB, macOS has 30 free and one less for each file.
        let ledger = GlobalKVCacheBudget(capFraction: 0.5, activationReserveBytes: 0, memorySnapshot: {
            .init(total: 2 * half, active: half - UInt64(31 * mib), cache: 0,
                  systemAvailable: UInt64(30 * mib - held.bytesInUse))
        }, memoryOnlyPool: pool)
        let owner = DroppingOwner(held)
        let loadable = ledger.bestCaseFreeForLoadGb(headroomGb: 0)
        for index in 0..<30 { #expect(owner.add(index, bytes: mib, ledger: ledger)) }
        #expect(held.bytesInUse == 20 * mib && held.snapshot.counts.noRoom == 0)
        #expect(ledger.processLedger.snapshot().remainingBytes == UInt64(10 * mib))
        let sample = ledger.memoryHeadroomSnapshot()
        #expect(sample.waitingFileBytes == UInt64(20 * mib) && sample.loadCommittedBytes == 0)
        #expect(ledger.bestCaseFreeForLoadGb(headroomGb: 0) == loadable)
        let request = try #require(ledger.reserveHostBuffers(bytes: UInt64(3 * mib)))
        #expect(ledger.memoryHeadroomSnapshot().loadCommittedBytes == UInt64(3 * mib))
        request.closeAfterDroppingBuffers()
        held.releaseAll()
        #expect(await ledger.outstandingReservedBytes() == 0)
    }

    @Test("what a load could have at best stays the same while files wait, and the load gate still sees them")
    func waitingFilesDoNotHideMemoryFromALoad() async throws {
        let mib = 1 << 20, gib: UInt64 = 1 << 30
        let held = table(64 * mib), pool = MemoryOnlyCheckpointPool()
        pool.heldFiles = held
        let ledger = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0, memorySnapshot: {
            .init(total: 100 * gib, active: 20 * gib, cache: 0, systemAvailable: 40 * gib - UInt64(held.bytesInUse))
        }, currentSystemAvailable: { 40 * gib - UInt64(held.bytesInUse) }, memoryOnlyPool: pool)
        let owner = DroppingOwner(held)
        let best = ledger.bestCaseFreeForLoadGb(headroomGb: 0), now = ledger.availableForLoadGb()
        #expect(abs(best - 50) < 0.001 && abs(now - 30) < 0.001)
        for index in 0..<48 { #expect(owner.add(index, bytes: mib, ledger: ledger)) }
        #expect(ledger.bestCaseFreeForLoadGb(headroomGb: 0) == best)
        #expect(ledger.availableForLoadGb() == now - 48.0 / 1_024)
        #expect(ledger.availableForLoadGb(checkingNow: true) == ledger.availableForLoadGb())
        held.releaseAll()
        #expect(ledger.availableForLoadGb() == now)
    }

    @Test("a waiting file goes to disk past macOS's file cache, byte for byte at every length", arguments: [
        1, 16_383, 16_384, 40_000, (8 << 20) - 1, 8 << 20, (20 << 20) + 5,
    ])
    func directWritesStayOutOfTheFileCache(bytes: Int) throws {
        let memory = try #require(SSDHeldMemory(bytes: bytes)), page = Int(getpagesize())
        var content = Data(count: bytes)
        content.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        _ = try #require(memory.append([content]))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("held-direct-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        try #require(file >= 0)
        defer { close(file) }
        try memory.writeDirectly(to: file, until: nil)
        // What macOS holds of the file, asked before anything reads it: at most the part behind the last whole page.
        let length = (bytes + page - 1) / page * page
        let mapped = try #require(mmap(nil, length, PROT_READ, MAP_SHARED, file, 0))
        try #require(mapped != MAP_FAILED)
        var resident = [CChar](repeating: 0, count: length / page)
        #expect(mincore(mapped, length, &resident) == 0)
        munmap(mapped, length)
        #expect(resident.dropLast(bytes % page == 0 ? 0 : 1).allSatisfy { $0 & CChar(MINCORE_INCORE) == 0 })
        #expect(try Data(contentsOf: url) == content)
        #expect(throws: CancellationError.self) { try memory.writeDirectly(to: file, until: .now) }
    }

    @Test("a waiting file's memory goes back to macOS with its last reader")
    func heldMemoryIsUnmappedWithItsLastView() throws {
        var memory = SSDHeldMemory(bytes: 40_000)
        weak var mapping = memory
        let first = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0) }), second = Data(repeating: 9, count: 5_000)
        var views = [try #require(memory?.append([first.prefix(3), first.dropFirst(3)])), try #require(memory?.append([second]))]
        #expect(views == [first, second])
        #expect(memory?.append([]) == nil && memory?.append([Data(count: 40_000)]) == nil)
        #expect(SSDHeldMemory(bytes: 0) == nil)
        memory = nil
        views.removeFirst()
        #expect(mapping != nil && views == [second])
        views.removeAll()
        #expect(mapping == nil)
    }

    @Test("while requests use the memory a new file takes the oldest one's place, and the files shrink")
    func requestsShrinkTheFiles() async throws {
        // 9 MiB to share, 8 for the files at most, 2 of them left to requests.
        let mib = 1 << 20, half: UInt64 = 20 << 30
        let ledger = GlobalKVCacheBudget(capFraction: 0.5, activationReserveBytes: 0, memorySnapshot: {
            .init(total: 2 * half, active: half - UInt64(9 * mib), cache: 0, systemAvailable: half)
        })
        #expect(ledger.processLedger.snapshot().remainingBytes == UInt64(9 * mib))
        let held = table(8 * mib), owner = DroppingOwner(held)
        func add(_ index: Int) -> Bool { owner.add(index, bytes: mib, ledger: ledger) }
        for index in 0..<12 { #expect(add(index)) }
        #expect(held.bytesInUse == 7 * mib)
        #expect(!SSDHeldFiles.holds(owner.url(4)) && SSDHeldFiles.holds(owner.url(5)), "the oldest leave")
        let request = try #require(ledger.reserveHostBuffers(bytes: UInt64(2 * mib)))
        #expect(held.bytesInUse == 7 * mib, "the free part was enough")
        #expect(add(12))
        #expect(held.bytesInUse == 5 * mib, "a new file gives the requests their part back")
        #expect(held.snapshot.counts.noRoom == 0)
        request.closeAfterDroppingBuffers()
        #expect(add(13) && add(14) && held.bytesInUse == 7 * mib)
        held.releaseAll()
        #expect(await ledger.outstandingReservedBytes() == 0)
    }

    @Test("a long prompt that holds the memory for a moment pushes no wanted file to disk; a full room still does")
    func requestsMemoryDoesNotWriteWantedFiles() async throws {
        let mib = 1 << 20, half: UInt64 = 20 << 30
        let ledger = GlobalKVCacheBudget(capFraction: 0.5, activationReserveBytes: 0, memorySnapshot: {
            .init(total: 2 * half, active: half - UInt64(12 * mib), cache: 0, systemAvailable: half)
        })
        let held = table(8 * mib), owner = DroppingOwner(held)
        func add(_ index: Int, continues: Bool = true) -> Bool {
            owner.add(index, bytes: mib, ledger: ledger, continues: continues)
        }
        #expect(add(0, continues: false))
        for index in 1..<6 { #expect(add(index)) }
        let request = try #require(ledger.reserveHostBuffers(bytes: UInt64(5 * mib)))
        #expect(held.bytesInUse == 6 * mib)
        #expect(add(6) == false, "even without the unwanted one it doesn't fit beside the request")
        #expect(owner.settled == [0] && held.bytesInUse == 5 * mib)
        #expect(held.snapshot.counts.noRoom == 1)
        request.closeAfterDroppingBuffers()
        for index in 7..<11 { #expect(add(index)) }
        #expect(owner.settled == [0, 1] && held.bytesInUse == 8 * mib, "over the budget the oldest one leaves, wanted or not")
        held.releaseAll()
        #expect(await ledger.outstandingReservedBytes() == 0)
    }

    /// Memory in MiB of a Mac on which this process may still use `own` and macOS has `free` without the waiting files.
    private final class SharedMac: @unchecked Sendable {
        private let lock = NSLock(), held: SSDHeldFiles
        private var own: Int, free: Int
        init(_ held: SSDHeldFiles, own: Int, free: Int) { (self.held, self.own, self.free) = (held, own, free) }
        func set(own: Int? = nil, free: Int? = nil) {
            lock.withLock { (self.own, self.free) = (own ?? self.own, free ?? self.free) }
        }
        var ledger: GlobalKVCacheBudget {
            let half: UInt64 = 20 << 30, pool = MemoryOnlyCheckpointPool()
            pool.heldFiles = held
            return GlobalKVCacheBudget(capFraction: 0.5, activationReserveBytes: 0, memorySnapshot: { [self] in
                lock.withLock {
                    .init(total: 2 * half, active: half - UInt64(own << 20), cache: 0,
                          systemAvailable: UInt64(max(0, free << 20 - held.bytesInUse)))
                }
            }, memoryOnlyPool: pool)
        }
    }

    @Test("another program's memory comes out of the waiting files step by step; this process's own requests don't count")
    func otherProgramsComeFirst() async throws {
        let mib = 1 << 20, held = table(16 * mib), owner = DroppingOwner(held)
        let mac = SharedMac(held, own: 40, free: 100), ledger = mac.ledger
        for index in 0..<12 { #expect(owner.add(index, bytes: mib, ledger: ledger)) }
        func yielded() -> Int { held.yieldToOtherPrograms(ledger: ledger); return held.bytesInUse / mib }
        #expect(yielded() == 12)
        // 16 MiB are left with the files': a quarter of the budget stays free beside them.
        mac.set(free: 16)
        #expect(yielded() == 12 && owner.settled.isEmpty)
        mac.set(free: 15)
        #expect(yielded() == 11 && !SSDHeldFiles.holds(owner.url(0)), "the oldest one, and no more than is missing")
        mac.set(free: 9)
        #expect(yielded() == 7 && yielded() == 5 && yielded() == 5)
        // As little is free, but it is this process that uses it.
        mac.set(own: 8)
        #expect(yielded() == 5)
        mac.set(own: 3, free: 6)
        #expect(yielded() == 4, "but half of the free part stays free whoever uses the memory")
        #expect(owner.settled.isEmpty, "a disk is too slow for a program that takes memory: nothing is written")
        #expect(held.snapshot.counts.released["programs"] == 12 - held.snapshot.files)
        held.releaseAll()
        #expect(await ledger.outstandingReservedBytes() == 0)
    }

    @Test("the next look comes before a program that takes 30 GiB a second could have used up the spare part")
    func looksOftenWhenItGetsTight() {
        let gib: UInt64 = 1 << 30
        #expect(SSDHeldFilesPolicy.nextLook(spare: 200 * gib) == .seconds(1))
        #expect(SSDHeldFilesPolicy.nextLook(spare: 15 * gib) == .milliseconds(500))
        #expect(SSDHeldFilesPolicy.nextLook(spare: 3 * gib) == .milliseconds(100))
        #expect(SSDHeldFilesPolicy.nextLook(spare: 0) == .milliseconds(50))
    }

    @Test("the files give other programs their memory without any request or new file")
    func otherProgramsAreServedInTheBackground() async throws {
        let mib = 1 << 20, held = table(16 * mib), owner = DroppingOwner(held)
        let mac = SharedMac(held, own: 40, free: 100), ledger = mac.ledger
        for index in 0..<12 { #expect(owner.add(index, bytes: mib, ledger: ledger)) }
        mac.set(free: 8)
        let started = ContinuousClock.now
        while held.bytesInUse > 4 * mib, started.duration(to: .now) < .seconds(20) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(held.bytesInUse == 4 * mib)
        held.releaseAll()
    }

    @Test("what was used survives an unload and a restart, what nobody used does not")
    func unloadWritesWhatWasUsed() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 1_025)
        defer { f.remove() }
        let held = table(1 << 30)
        let store = try f.makeStore(incrementalCheckpoints: true, heldFiles: held)
        let tokens = f.tokens
        #expect(try await Delta.turn(f, store, id: 1, restores: nil, donates: 256) == [256])
        #expect(try await Delta.turn(f, store, id: 2, restores: 256, donates: 512) == [512])
        #expect(await stage(f, store, id: 3) == 512)
        f.tokens = tokens.map { $0 + 50 }
        single(store, 4)
        #expect(try await Delta.turn(f, store, id: 4, restores: nil, donates: 256) == [256])
        let unread = f.file(store)
        f.tokens = tokens
        #expect(files(f).isEmpty)
        await store.closeAndWait()
        #expect(held.bytesInUse == 0)
        #expect(files(f).count == 2 && !onDisk(unread))
        #expect(held.snapshot.counts.persisted == 2)
        #expect(held.snapshot.counts.released == ["unload": 1])

        let reloaded = try f.makeStore(incrementalCheckpoints: true, heldFiles: held)
        try Delta.expectExact(f, reloaded, position: 512, files: 2)
        #expect(await stage(f, reloaded, id: 5) == 512)
        await reloaded.closeAndWait()
    }

    /// What a request leaves waiting: a conversation, a prompt without a hint, a
    /// beginning the fleet shares.
    enum Origin: CaseIterable {
        case conversation, unknown, single
        var demand: SSDCheckpointDonationDemand? {
            switch self {
            case .conversation: .init(repeatedPrefixTokens: 0, expectsFollowUp: true)
            case .unknown: nil
            case .single: .init(repeatedPrefixTokens: 1_024)
            }
        }
    }

    @Test("a conversation nobody continued yet waits up to its TTL and survives an unload; only single prompts are lost",
          arguments: Origin.allCases, [Int64(0), 1_700])
    func unloadKeepsConversations(origin: Origin, age: Int64) async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table()
        let store = try f.makeStore(heldFiles: held)
        if let demand = origin.demand { store.registerDonationDemand(demand, requestID: .init(1)) }
        #expect(try await f.donate(store, receipt: 1) == [256])
        held.expire(now: Int64(Date().timeIntervalSince1970) + age)
        #expect((held.bytesInUse > 0) == (origin != .single || age == 0), "a single prompt waits 20 minutes")
        #expect(files(f).isEmpty)
        await store.closeAndWait()
        #expect(files(f).count == (origin == .single ? 0 : 1))
        let reloaded = try f.makeStore(heldFiles: held)
        #expect(await stage(f, reloaded, id: 2) == (origin == .single ? 0 : 256))
        await reloaded.closeAndWait()
    }

    @Test("Only me: a key that outlives the process means no waiting, 0.11.2's limit, and a restart finds the last turn",
          arguments: [true, false])
    func onlyAProcessKeyWaits(persistent: Bool) async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table(), pool = MemoryOnlyCheckpointPool()
        pool.heldFiles = held
        let ledger = GlobalKVCacheBudget(capFraction: 0.5, activationReserveBytes: 0, memorySnapshot: {
            .init(total: 40 << 30, active: 0, cache: 0, systemAvailable: 40 << 30)
        }, memoryOnlyPool: pool)
        let root = f.root.appendingPathComponent("factory-\(persistent)")
        var environment = [SSDHeldFilesPolicy.flag: "1", "DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1",
                           "DARKBLOOM_PREFIX_CACHE_TEST_ROOT": root.path,
                           SSDPrefixCachePolicy.minEffectiveTokensFlag: "256"]
        if persistent { environment["DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY"] = "1" }
        let key = SymmetricKey(size: .bits256)
        defer { SSDWholeRootMaintainer.shared.stopPeriodicMaintenance(root: root) }
        func open() async throws -> SSDHybridCheckpointStore {
            try await SSDHybridCheckpointStoreFactory.build(
                modelId: "fixture", identity: f.identity, backendLayout: f.backendLayout, kvBudget: ledger,
                environment: environment, persistentKeyLoader: { _ in key }).get()
        }
        let store = try await open()
        #expect((store.config.heldFiles == nil) == persistent)
        // The last turn of a conversation, without a coordinator's hint.
        #expect(try await f.donate(store, receipt: 1) == [256])
        #expect(store.stats().filesWritten == (persistent ? 1 : 0))
        #expect((held.bytesInUse > 0) == !persistent)
        // A stop, then the next start.
        pool.releaseAll(reason: .shutdown)
        #expect(held.bytesInUse == 0)
        await store.closeAndWait()
        #expect(store.stats().filesWritten == (persistent ? 1 : 0), "a stop writes nothing its key would not outlive")
        let restarted = try await open()
        #expect(await stage(f, restarted, id: 2) == (persistent ? 256 : 0))
        await restarted.closeAndWait()
    }

    @Test("the newest are written first, for as long as the limit allows")
    func newestAreWrittenFirst() {
        let held = table(1_000), owner = DroppingOwner(held)
        for index in 0..<8 { #expect(owner.add(index, bytes: 10, continues: index != 6)) }
        // Just under three pauses: a busy Mac wakes a sleeper late, never early.
        owner.pause = .milliseconds(200)
        held.settleWanted(within: .milliseconds(590))
        #expect(owner.settled == [7, 5, 4], "6 is a single prompt; the third began within the limit")
        #expect(held.snapshot.files == 5)
        held.settleWanted(within: .milliseconds(590))
        #expect(owner.settled == [7, 5, 4], "a switch's load has only what its unload left of the limit")
        owner.pause = .zero
        held.settleWanted(within: .seconds(5))
        #expect(owner.settled == [7, 5, 4, 3, 2, 1, 0] && held.snapshot.files == 1)
    }

    @Test("a disk too slow for the limit costs the saved work, not the switch: the write stops within the file")
    func slowDiskStopsAtTheLimit() async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table(), pool = MemoryOnlyCheckpointPool()
        pool.heldFiles = held
        let store = try f.makeStore(heldFiles: held)
        #expect(try await f.donate(store) == [256])
        #expect(await stage(f, store, id: 2) == 256)
        let pieces = LockedCounter()
        store.beforeWriteChunkForTesting = { _ in
            pieces.add()
            Thread.sleep(forTimeInterval: 0.05)
        }
        held.settleWanted(within: .milliseconds(20))
        #expect(pieces.value == 1, "the limit is looked at before every part")
        #expect(held.prometheusMetrics.contains("darkbloom_ssd_held_disk_bytes_total 0\n"))
        #expect(held.snapshot.files == 1 && held.snapshot.counts.persisted == 0)
        #expect(files(f).isEmpty, "no part of it is left on disk")
        pool.releaseAll(reason: .load)
        #expect(held.bytesInUse == 0 && held.snapshot.counts.released == ["load": 1])
        #expect(await stage(f, store, id: 3) == 0, "an ordinary miss")
        store.beforeWriteChunkForTesting = nil
        await store.closeAndWait()
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    @Test("a smaller budget writes what was used or will be continued, off the caller's path")
    func smallerBudgetWritesFirst() async throws {
        for origin in Origin.allCases {
            let f = try SSDHybridCheckpointTestFixture()
            defer { f.remove() }
            let held = table()
            let store = try f.makeStore(heldFiles: held)
            if let demand = origin.demand { store.registerDonationDemand(demand, requestID: .init(1)) }
            #expect(try await f.donate(store, receipt: 1) == [256])
            #expect(held.setBudget(held.bytesInUse) == nil)
            await held.setBudget(0)?.value
            #expect(held.bytesInUse == 0)
            #expect(files(f).count == (origin == .single ? 0 : 1))
            #expect(await stage(f, store, id: 2) == (origin == .single ? 0 : 256))
            await store.closeAndWait()
        }
    }

    @Test("sleep writes what was used before the memory goes")
    func sleepWritesWhatWasUsed() async throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let held = table()
        let pool = MemoryOnlyCheckpointPool()
        pool.heldFiles = held
        let store = try f.makeStore(heldFiles: held)
        #expect(try await f.donate(store) == [256])
        #expect(await stage(f, store, id: 2) == 256)
        pool.releaseAll(reason: .sleep)
        #expect(held.bytesInUse == 0 && files(f).count == 1)
        await store.closeAndWait()
        let restarted = try f.makeStore(heldFiles: held)
        #expect(await stage(f, restarted, id: 3) == 256)
        await restarted.closeAndWait()
    }

    @Test("a model load writes what was used first; memory pressure drops at once; both are counted")
    func loadWritesPressureDrops() async throws {
        for pressure in [false, true] {
            let f = try SSDHybridCheckpointTestFixture()
            defer { f.remove() }
            let held = table()
            let pool = MemoryOnlyCheckpointPool()
            pool.heldFiles = held
            let store = try f.makeStore(heldFiles: held)
            #expect(try await f.donate(store) == [256])
            #expect(await stage(f, store, id: 2) == 256)
            if pressure {
                pool.releaseAll(reason: .pressure)
            } else {
                await pool.settleHeldFilesForLoad()
                pool.releaseAll(reason: .load)
            }
            #expect(held.bytesInUse == 0)
            #expect(files(f).count == (pressure ? 0 : 1))
            #expect(await stage(f, store, id: 3) == (pressure ? 0 : 256))
            #expect(held.snapshot.counts.released == (pressure ? ["pressure": 1] : [:]))
            #expect(held.prometheusMetrics.contains(
                "darkbloom_ssd_held_released_files_total{reason=\"pressure\"} \(pressure ? 1 : 0)\n"))
            await store.closeAndWait()
        }
    }

    @Test("only Macs from 96 GB with 16 GiB to spare; up to 24 GiB, 48 from 256 GB on, two thirds of the KV headroom; an owner's size may be smaller")
    func policy() {
        let gib: UInt64 = 1 << 30, key = SSDHeldFilesPolicy.capFlag
        func budget(_ headroom: UInt64, _ memory: UInt64, _ environment: [String: String] = [:]) -> Int {
            SSDHeldFilesPolicy.budgetBytes(
                fleetKVHeadroomBytes: headroom * gib, physicalMemoryBytes: memory * gib,
                environment: [SSDHeldFilesPolicy.flag: "1"].merging(environment) { $1 }) >> 30
        }
        #expect(budget(31, 96) == 20, "96 GB with Gemma and Qwen4")
        #expect(budget(24, 96) == 16, "with Gemma and two models of 20 GiB")
        #expect(budget(64, 96) == 24 && budget(200, 255) == 24)
        #expect(budget(165, 256) == 48 && budget(400, 512) == 48 && budget(60, 256) == 40)
        #expect(budget(23, 96) == 0, "15.3 GiB: a busy Mac's files would leave before they are read")
        #expect(budget(40, 64) == 0 && budget(12, 32) == 0)
        #expect(budget(44, 96, [key: "8192"]) == 8 && budget(40, 64, [key: "8192"]) == 8)
        #expect(budget(400, 512, [key: "65536"]) == 64)
        #expect(!SSDHeldFilesPolicy.isEnabled(environment: [:]), "until it has passed the memory test")
        for on in ["1", "true", " Yes ", "ON"] {
            #expect(SSDHeldFilesPolicy.isEnabled(environment: [SSDHeldFilesPolicy.flag: on]))
        }
        for off in ["0", "false", " No ", "off"] {
            #expect(!SSDHeldFilesPolicy.isEnabled(environment: [SSDHeldFilesPolicy.flag: off]))
            #expect(budget(64, 512, [SSDHeldFilesPolicy.flag: off]) == 0)
        }
        let small = [SSDHeldFilesPolicy.smallFlag: "1"]
        #expect(budget(18, 96) == 0 && budget(18, 96, small) == 12, "96 GB with Gemma, Qwen4 and a third model")
        #expect(budget(15, 96, small) == 10 && budget(14, 96, small) == 0, "9.3 GiB")
        #expect(budget(31, 96, small) == 20 && budget(400, 512, small) == 48, "where 16 GiB fit, nothing changes")
        #expect(budget(40, 64, small) == 0, "still only from 96 GB on")
        #expect(budget(18, 96, small.merging([SSDHeldFilesPolicy.flag: "0"]) { $1 }) == 0, "does nothing on its own")
        #expect(budget(18, 96, [SSDHeldFilesPolicy.smallFlag: "0"]) == 0)
        for name in [SSDHeldFilesPolicy.flag, key, SSDHeldFilesPolicy.smallFlag] {
            #expect(LaunchAgentForwardingRegistry.providerEnvironment(from: [name: "0"], injected: [])[name] == "0",
                    "\(name) must reach the installed service")
        }
    }
}
