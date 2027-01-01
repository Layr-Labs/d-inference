// Copyright © 2026 Eigen Labs.

import Foundation

/// The kernel list of the model a start loads first, begun before that load.
///
/// In a first start after an update the first answer waits for that list
/// (`KernelWarmup`), so what begins sooner ends sooner. Nothing else changes:
/// the same kernels compile.
///
/// One list compiles at a time, and a second start is refused. So the load of
/// the same model takes this one over instead of starting its own; the load of
/// another model, and the end of a start that loaded nothing, end it.
final class EarlyKernelList: @unchecked Sendable {
    static let shared = EarlyKernelList()

    private struct Begun {
        let modelID: String
        let modelType: String?
        let list: KernelWarmup
        let start = ContinuousClock.now
    }

    private let startList: @Sendable (_ modelID: String, _ modelType: String?) -> KernelWarmup
    private let lock = NSLock()
    private var begun: Begun?

    init(
        startList: @escaping @Sendable (_ modelID: String, _ modelType: String?) -> KernelWarmup = {
            KernelWarmup.start(modelID: $0, modelType: $1)
        }
    ) {
        self.startList = startList
    }

    /// Call after the runtime metallib is bound to MLX, and only once it is
    /// certain that this process loads `model`.
    func begin(_ model: ModelInfo) {
        let list = startList(model.id, model.modelType)
        guard list.isStarted else { return }
        lock.withLock { begun = Begun(modelID: model.id, modelType: model.modelType, list: list) }
        Self.say("\(model.id): kernel list begun before its load")
    }

    /// For the load of a model, before it starts a list: the one begun for
    /// exactly this model, once. Any other one ends here.
    func takeOver(modelID: String, modelType: String?) -> KernelWarmup? {
        guard let begun = takeBegun() else { return nil }
        guard begun.modelID == modelID, begun.modelType == modelType else {
            begun.list.abandon()
            Self.say("\(begun.modelID): kernel list ended, \(modelID) loads first")
            return nil
        }
        Self.say("\(modelID): kernel list begun \(ContinuousClock.now - begun.start) before its load, taken over")
        return begun.list
    }

    /// The start loaded what it could, or ended before: a list nobody took ends.
    func end() {
        guard let begun = takeBegun() else { return }
        begun.list.abandon()
        Self.say("\(begun.modelID): kernel list ended, nothing loaded it")
    }

    private func takeBegun() -> Begun? {
        lock.withLock {
            defer { begun = nil }
            return begun
        }
    }

    private static func say(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data("[kernel-list] \(line)\n".utf8))
    }
}
