// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLMCommon

/// Three ways to load the models of a start sooner while nobody is served. Each
/// is off unless its switch is exactly `1`, the default of the first two on an
/// M5 Ultra (`SDKFeatureDefaults.m5UltraOnly`), and none replaces a check.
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
/// - Weights in place: the read that verifies the first model of the start
///   keeps every tensor in the memory it hashed (`HeldWeightTensors`), and the
///   load takes it over instead of reading the files a second time. Before the
///   model's digest is accepted nothing can reach that memory. Whatever is in
///   doubt, the load reads and checks the files as before. Only for a model
///   whose load is known beforehand (`HeldWeightNames`), so that no memory is
///   kept for a tensor it leaves out.
///
/// A server calls `willLoad` before each model of its start and `end` after the
/// last one, which leaves MLX with 4 readers and drops a read nobody took.
final class StartupWeightReading: @unchecked Sendable {
    static let earlyReadKey = "DARKBLOOM_STARTUP_EARLY_READ"
    static let manyReadersKey = "DARKBLOOM_STARTUP_MANY_READERS"
    static let weightsInPlaceKey = "DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE"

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
    private let putsInPlace: Bool
    private let setManyReaders: @Sendable (Bool) -> Void
    private let lock = NSLock()
    private var next: Model?
    private var early: EarlyRead?
    /// Set by the first load of the start.
    private var hasBegun = false
    /// The model whose weights its load may take from the read, and how many
    /// loads had done so before it.
    private var holding: (modelID: String, handOvers: Int)?
    private let reading = DispatchGroup()

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        setManyReaders: @escaping @Sendable (Bool) -> Void = { ArrayReaders.setMany($0) }
    ) {
        readsEarly = environment[Self.earlyReadKey] == "1"
        usesManyReaders = environment[Self.manyReadersKey] == "1"
        putsInPlace = environment[Self.weightsInPlaceKey] == "1"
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
            holding = putsInPlace && nobodyIsServed && !hasBegun
                ? (modelID, HeldWeightTensors.handOvers.loads) : nil
            hasBegun = true
        }
    }

    /// Whether the first model of a start may take its weights from a read.
    var putsWeightsInPlace: Bool { putsInPlace }

    /// Whether the read of `modelID` may keep the weights for its load.
    func holdsWeights(of modelID: String) -> Bool { lock.withLock { holding?.modelID == modelID } }

    /// The loading model has every weight in memory and reads its files no more
    /// (`WeightLoadObserver.didReadWeights`).
    func weightsAreInPlace(read: @escaping Read) {
        let held = lock.withLock {
            defer { holding = nil }
            return holding
        }
        if let held {
            let taken = HeldWeightTensors.handOvers
            Self.say(
                "\(held.modelID) weights "
                    + (taken.loads > held.handOvers
                        ? "taken over from the read"
                        : "read again, as without the switch: "
                            + (HeldWeightTensors.refusal ?? "nothing was kept")))
        }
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

    /// A local API has opened in the middle of a load: the arrays not begun yet
    /// are read as while somebody may be served.
    func localAPIHasOpened() {
        if usesManyReaders { setManyReaders(false) }
    }

    /// After the last model of the start, or when the start stops.
    func end() {
        if usesManyReaders { setManyReaders(false) }
        lock.withLock { (next, early, holding, hasBegun) = (nil, nil, nil, false) }
    }

    private static func say(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data("[startup-read] \(line)\n".utf8))
    }
}
