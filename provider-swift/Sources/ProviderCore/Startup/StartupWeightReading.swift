// Copyright © 2026 Eigen Labs.

import Foundation
import MLX

/// Two ways to load the models of a start sooner while nobody is served. Both
/// are off unless their switch is exactly `1`, the default on an M5 Ultra
/// (`SDKFeatureDefaults.m5UltraOnly`), and neither replaces a check.
///
/// - Early read: once the weights of one model are in place, the disk and most
///   cores wait until it has checked itself. The read that verifies the next
///   model's files (`VerifiedWeightFiles.read`) runs in that time, and the
///   next model's load takes its result instead of reading them itself. What
///   the load does with it is unchanged: it compares the digest with the
///   accepted ones and checks every chunk against it in the buffer the weights
///   stay in, so a file changed since the early read is refused as one changed
///   since an ordinary read is.
/// - Many readers: MLX reads 16 arrays of the weights at a time instead of 4
///   (`ArrayReaders`), each checked by its reader as before.
///
/// A server calls `willLoad` before each model of its start and `end` after the
/// last one, which leaves MLX with 4 readers and drops a read nobody took.
final class StartupWeightReading: @unchecked Sendable {
    static let earlyReadKey = "DARKBLOOM_STARTUP_EARLY_READ"
    static let manyReadersKey = "DARKBLOOM_STARTUP_MANY_READERS"

    typealias Read = @Sendable (_ directory: URL, _ modelID: String) -> VerifiedWeightFiles?

    /// A model whose load will read and verify the files in `directory`.
    struct Model: Equatable, Sendable {
        let id: String
        let directory: URL
    }

    private struct EarlyRead {
        let model: Model
        let task: Task<VerifiedWeightFiles?, Never>
    }

    private let readsEarly: Bool
    private let usesManyReaders: Bool
    private let setManyReaders: @Sendable (Bool) -> Void
    private let lock = NSLock()
    private var next: Model?
    private var early: EarlyRead?
    private let reading = DispatchGroup()

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        setManyReaders: @escaping @Sendable (Bool) -> Void = { ArrayReaders.setMany($0) }
    ) {
        readsEarly = environment[Self.earlyReadKey] == "1"
        usesManyReaders = environment[Self.manyReadersKey] == "1"
        self.setManyReaders = setManyReaders
    }

    /// Before the load of `modelID`. `next` is the model of the start after it,
    /// nil when its load does not read its files this way. While somebody may
    /// be served, this load and the read of `next` are ordinary ones.
    func willLoad(_ modelID: String, next: Model?, nobodyIsServed: Bool) {
        if usesManyReaders { setManyReaders(nobodyIsServed) }
        lock.withLock {
            self.next = readsEarly && nobodyIsServed ? next : nil
            // A read for a model the start left out.
            if early?.model.id != modelID { early = nil }
        }
    }

    /// The loading model has every weight in memory and reads its files no more
    /// (`WeightLoadObserver.didReadWeights`).
    func weightsAreInPlace(read: @escaping Read) {
        lock.withLock {
            guard let model = next, early == nil else { return }
            next = nil
            let reading = reading
            reading.enter()
            // Below the tasks of the model that checks itself meanwhile. The
            // read decides by itself whether the Mac has the memory to keep the
            // files in the file cache (`VerifiedReadMode`).
            early = EarlyRead(model: model, task: Task.detached(priority: .utility) {
                defer { reading.leave() }
                let start = ContinuousClock.now
                let files = read(model.directory, model.id)
                Self.say("\(model.id) read early in \(ContinuousClock.now - start)\(files == nil ? ", unreadable" : "")")
                return files
            })
        }
    }

    /// The files of an early read of exactly this model, once; nil when there
    /// was none or it could not read them, and the load then reads them itself.
    func take(_ modelID: String, directory: URL) async -> VerifiedWeightFiles? {
        let taken = lock.withLock { () -> EarlyRead? in
            defer { early = nil }
            return early?.model == Model(id: modelID, directory: directory) ? early : nil
        }
        return await taken?.task.value
    }

    /// For a model about to time its kernels, which a read beside it would disturb.
    func waitUntilRead() { reading.wait() }

    /// After the last model of the start, or when the start stops.
    func end() {
        if usesManyReaders { setManyReaders(false) }
        lock.withLock { (next, early) = (nil, nil) }
    }

    private static func say(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data("[startup-read] \(line)\n".utf8))
    }
}
