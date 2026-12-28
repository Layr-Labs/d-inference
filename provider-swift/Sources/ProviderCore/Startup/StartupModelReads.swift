// Copyright © 2026 Eigen Labs.

import Foundation

/// The reads for the registration of a start that loads model by model
/// (`DARKBLOOM_START_MODEL_BY_MODEL`): the model loaded first is read first and
/// loads at once, and the others are read one after the other beside it.
///
/// This is the one place that begins a read, and each model's only once. The
/// reads behind the first begin with whatever comes first: the loading model
/// has its weights in place, its load ends, the loading order reaches a model
/// that isn't read yet, or ten seconds have passed since the first read.
///
/// A read and a model that times its kernels don't run side by side: the timing
/// waits for a read under way, and the next read waits for the timing.
///
/// Until every model is read, the start opens no local API, doesn't connect and
/// sends nothing (`ProviderLoop.hasRegistrationNumbers`, `report`).
public final class StartupModelReads: @unchecked Sendable {
    /// Off unless exactly `1`, the default on an M5 Ultra
    /// (`SDKFeatureDefaults.startupReadsOnce`); acts only
    /// together with `RegistrationRead`.
    public static let environmentKey = "DARKBLOOM_START_MODEL_BY_MODEL"

    public static func isOn(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[environmentKey] == "1" && RegistrationRead.isOn(environment: environment)
    }

    /// How long after the first read the others begin at the latest. A load
    /// that hangs, or never says that its weights are in place, holds up the
    /// local API no longer than this.
    static let ceiling: Duration = .seconds(10)

    private enum State { case unread, reading, read }

    private struct Waiter {
        let modelID: String?
        let continuation: CheckedContinuation<Void, Never>
    }

    private let models: [ModelInfo]
    private let ceiling: Duration
    private let read: @Sendable (_ model: ModelInfo) -> RegistrationRead.Numbers
    private let enter: @Sendable (_ modelID: String, _ numbers: RegistrationRead.Numbers) async -> Void

    private let lock = NSCondition()
    private var states: [String: State]
    private var numbers = RegistrationRead.Numbers()
    private var goesOn = false
    private var loading: String?
    private var isAtFiles = false
    private var isTiming = false
    private var readsBesideTiming = false
    private var hasStopped = false
    private var waiters: [Waiter] = []
    private var reports: [@Sendable () -> Void] = []

    /// `models`: in the order they are read, the one loaded first at the front.
    /// `enter` files the numbers of one model and calls `entered` in the same
    /// step.
    init(
        models: [ModelInfo], ceiling: Duration = StartupModelReads.ceiling,
        read: @escaping @Sendable (_ model: ModelInfo) -> RegistrationRead.Numbers,
        enter: @escaping @Sendable (_ modelID: String, _ numbers: RegistrationRead.Numbers) async -> Void
    ) {
        self.models = models
        self.ceiling = ceiling
        self.read = read
        self.enter = enter
        states = Dictionary(models.map { ($0.id, .unread) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - What begins a read

    /// The first read, before anything loads.
    func begin() { lock.withLock { beginNext(isFirst: true) } }

    /// The others may begin; whoever says so second changes nothing.
    func goOn() {
        lock.withLock {
            goesOn = true
            beginNext()
        }
    }

    /// The loading order reaches `modelID`, and begins its read itself if
    /// nobody has. Returns once its numbers are entered; false when the start
    /// stops first.
    func loadBegins(_ modelID: String) async -> Bool {
        lock.withLock {
            loading = modelID
            guard states[modelID] != .read else { return }
            goesOn = true
            beginNext()
        }
        await waitUntilRead(modelID)
        return !isStopped
    }

    /// At every end of a load, good or bad.
    func loadEnds() {
        lock.withLock {
            (loading, isTiming, goesOn) = (nil, false, true)
            beginNext()
        }
    }

    /// For a model about to time its kernels, which a read beside it would
    /// disturb: waits for one under way, but for none that hasn't begun.
    func timingBegins() {
        lock.withLock {
            isTiming = true
            while isAtFiles { lock.wait() }
        }
    }

    func timingEnds() {
        lock.withLock {
            isTiming = false
            beginNext()
        }
    }

    /// The start waits for the reads alone now, and a timing holds them up no
    /// longer: a load that hangs in one would keep this Mac from registering.
    func goOnBesideTiming() {
        lock.withLock {
            (goesOn, readsBesideTiming) = (true, true)
            beginNext()
        }
    }

    /// Only with `lock` held. The model the loading order waits for comes
    /// first. Beside a load that has its own read behind it a read leaves the
    /// cores to that model's checks. This is decided here because raising the
    /// priority later doesn't reach the threads that read and hash.
    private func beginNext(isFirst: Bool = false) {
        guard !hasStopped, goesOn || isFirst, !isTiming || readsBesideTiming,
            !states.values.contains(.reading)
        else { return }
        let unread = models.filter { states[$0.id] == .unread }
        guard let model = unread.first(where: { $0.id == loading }) ?? unread.first else { return }
        let isBesideALoad = loading.map { states[$0] == .read } ?? false
        states[model.id] = .reading
        isAtFiles = true
        Task.detached(priority: isBesideALoad ? .utility : .userInitiated) { [self] in
            let numbers = read(model)
            leaveFiles()
            await enter(model.id, numbers)
        }
    }

    /// Before the numbers are entered: a load that waits here for its timing
    /// must not depend on the service that enters them.
    private func leaveFiles() {
        lock.withLock {
            isAtFiles = false
            lock.broadcast()
        }
    }

    // MARK: - What waits for a read

    /// The numbers of `modelID` are filed: it may load, and the next read may
    /// begin. Returns all numbers with the last model, nil before.
    func entered(_ modelID: String, _ one: RegistrationRead.Numbers) -> RegistrationRead.Numbers? {
        var (woken, due): ([Waiter], [@Sendable () -> Void]) = ([], [])
        var isFirst = false
        let all = lock.withLock { () -> RegistrationRead.Numbers? in
            guard !hasStopped else { return nil }
            isFirst = !states.values.contains(.read)
            numbers.hashes.merge(one.hashes) { _, new in new }
            numbers.fingerprints.merge(one.fingerprints) { _, new in new }
            states[modelID] = .read
            beginNext()
            woken = waiters.filter { isOver(for: $0.modelID) }
            waiters.removeAll { isOver(for: $0.modelID) }
            guard isEveryModelRead else { return nil }
            (due, reports) = (reports, [])
            return numbers
        }
        for waiter in woken { waiter.continuation.resume() }
        for report in due { report() }
        if isFirst, all == nil {
            Task.detached(priority: .userInitiated) { [weak self, ceiling] in
                try? await taskSleep(ceiling)
                self?.goOn()
            }
        }
        return all
    }

    /// Returns once `modelID` is read and entered, or the start stops. Nil, and
    /// a model this start didn't choose, wait for every model.
    func waitUntilRead(_ modelID: String?) async {
        await withCheckedContinuation { continuation in
            let isOver = lock.withLock { () -> Bool in
                if isOver(for: modelID) { return true }
                waiters.append(Waiter(modelID: modelID, continuation: continuation))
                return false
            }
            if isOver { continuation.resume() }
        }
    }

    func waitUntilFirstRead() async { await waitUntilRead(models.first?.id) }

    /// Behind the last load: what is still to be read, chosen models no load
    /// asked for included.
    func readTheRest() async {
        loadEnds()
        await waitUntilRead(nil)
    }

    func hasNumbers(of modelID: String) -> Bool { lock.withLock { states[modelID] == .read } }

    /// Sends what a start reports over the network, held back until every model
    /// is read. A start that stops before that sends nothing.
    func report(_ send: @escaping @Sendable () -> Void) {
        let isDue = lock.withLock { () -> Bool in
            if isEveryModelRead { return true }
            if !hasStopped { reports.append(send) }
            return false
        }
        if isDue { send() }
    }

    var heldReportsForTesting: Int { lock.withLock { reports.count } }

    // MARK: - A stop

    var isStopped: Bool { lock.withLock { hasStopped } }

    /// Nothing waits any more and no read begins; one under way ends behind the
    /// model it is at, and its numbers are not entered.
    func stop() {
        let woken = lock.withLock { () -> [Waiter] in
            defer { (waiters, reports) = ([], []) }
            hasStopped = true
            return waiters
        }
        for waiter in woken { waiter.continuation.resume() }
    }

    /// Only with `lock` held, as is the next one.
    private var isEveryModelRead: Bool { states.values.allSatisfy { $0 == .read } }

    private func isOver(for modelID: String?) -> Bool {
        if hasStopped { return true }
        guard let modelID, let state = states[modelID] else { return isEveryModelRead }
        return state == .read
    }
}
