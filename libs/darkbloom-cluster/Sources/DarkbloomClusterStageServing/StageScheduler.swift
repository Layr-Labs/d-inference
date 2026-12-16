import Foundation

public struct StageScheduledRequest: Equatable, Sendable {
    public let id: Int
    public let arrivalTime: Double
    public let admittedTime: Double
    public let firstTokenTime: Double
    public let completionTime: Double
    public let promptTokens: Int
    public let outputTokens: Int
    public let chunkTokens: Int
    public let chunks: Int
    public let decodeSteps: Int
    public let firstTokenHandoffBytes: Int
    public let decodeHandoffBytes: Int

    public var requestSeconds: Double { completionTime - arrivalTime }
    public var firstTokenSeconds: Double { firstTokenTime - arrivalTime }
    public var decodeSeconds: Double { completionTime - firstTokenTime }
    public var decodeTokensPerSecond: Double {
        guard outputTokens > 1, completionTime > firstTokenTime else { return 0 }
        return Double(outputTokens - 1) / (completionTime - firstTokenTime)
    }
    public var outputTokensPerSecond: Double {
        guard completionTime > arrivalTime else { return 0 }
        return Double(outputTokens) / (completionTime - arrivalTime)
    }
}

public struct StageScheduledOperation: Equatable, Sendable {
    public let stage: Int
    public let requestID: Int
    public let kind: StageScheduledOperationKind
    public let index: Int
    public let tokens: Int
    public let readyTime: Double
    public let startTime: Double
    public let finishTime: Double
    public let handoffBytes: Int
}

public enum StageScheduledOperationKind: String, Codable, Sendable {
    case prefillChunk
    case decodeStep
}

public struct StageScheduleResult: Equatable, Sendable {
    public let policy: StageSchedulingPolicy
    public let priority: StageSchedulingPriority
    public let maxActiveRequests: Int
    public let prefetchChunks: Int
    public let operations: [StageScheduledOperation]
    public let requests: [StageScheduledRequest]
    public let makespan: Double
    public let maximumPrefetchChunks: Int
}

public enum StageSchedulingPolicy: String, Codable, Sendable {
    /// One request at a time; each chunk passes both stages before the next.
    case serialPipeline
    /// One request at a time; rank 0 may have one chunk ahead of rank 1.
    case oneChunkLookahead
    /// Several active requests; rank 0 prefetches up to `prefetchChunks` and
    /// each idle stage chooses among every active request's ready work.
    case stageAware
}

public enum StageSchedulingPriority: String, Codable, Sendable {
    case fifo
    case oldestReady
    case decodeFirst
}

public struct StageScheduleConfiguration: Equatable, Sendable {
    public var policy: StageSchedulingPolicy
    public var maxActiveRequests: Int
    public var prefetchChunks: Int
    public var priority: StageSchedulingPriority

    public init(policy: StageSchedulingPolicy, maxActiveRequests: Int, prefetchChunks: Int,
                priority: StageSchedulingPriority) {
        self.policy = policy
        self.maxActiveRequests = maxActiveRequests
        self.prefetchChunks = prefetchChunks
        self.priority = priority
    }

    public static let serial = StageScheduleConfiguration(
        policy: .serialPipeline, maxActiveRequests: 1, prefetchChunks: 0, priority: .fifo)
    public static let lookahead = StageScheduleConfiguration(
        policy: .oneChunkLookahead, maxActiveRequests: 1, prefetchChunks: 1, priority: .fifo)
    public static func stageAware(maxActiveRequests: Int = 4, prefetchChunks: Int = 1,
                                  priority: StageSchedulingPriority = .oldestReady) -> StageScheduleConfiguration {
        StageScheduleConfiguration(policy: .stageAware, maxActiveRequests: max(1, maxActiveRequests),
                                   prefetchChunks: max(0, prefetchChunks), priority: priority)
    }
}

/// Deterministic two-stage discrete-event simulator for layer-split serving.
///
/// Each request is a chain of prompt-chunk operations and one-token decode
/// steps; every operation runs on one of the two ranks (stage 0 then stage 1).
/// A chunk or decode hand-off carries the residual stream across the cut and
/// takes `StageLinkModel.hopSeconds(bytes:)`; a selected token returns to rank
/// 0 for the next decode step. One rank runs one operation at a time. The
/// simulator enforces every causal dependency (prompt state order, token
/// availability, bounded chunk prefetch) and reports each operation's times,
/// so tests can assert ordering and buffer bounds, and the harness can compare
/// schedule policies on identical stage costs.
public enum StageScheduleSimulator {
    public static func run(requests: [StageRequest], geometry: StageModelGeometry, cut: Int,
                           devices: [StageDeviceProfile], link: StageLinkModel,
                           configuration: StageScheduleConfiguration) throws -> StageScheduleResult {
        guard devices.count == 2 else { throw StageError.scheduler("A layer split runs two ranks") }
        guard (1..<geometry.layerCount).contains(cut) else {
            throw StageError.invalidCut(cut: cut, layerCount: geometry.layerCount)
        }
        guard !requests.isEmpty else { throw StageError.scheduler("At least one request is required") }
        guard requests.allSatisfy({ $0.promptTokens > 0 && $0.outputTokens > 0 && $0.chunkTokens > 0 }) else {
            throw StageError.scheduler("Requests need positive prompt, output and chunk counts")
        }
        guard requests.map(\.id).count == Set(requests.map(\.id)).count else {
            throw StageError.scheduler("Request identifiers must be unique")
        }
        guard configuration.maxActiveRequests >= 1, configuration.prefetchChunks >= 0 else {
            throw StageError.scheduler("Schedule bounds must be positive")
        }
        if configuration.policy != .stageAware {
            guard configuration.maxActiveRequests == 1 else {
                throw StageError.scheduler("A single-request pipeline policy serves one active request")
            }
        }
        if configuration.policy == .serialPipeline, configuration.prefetchChunks != 0 {
            throw StageError.scheduler("The serial pipeline prefetches no chunk")
        }
        if configuration.policy == .oneChunkLookahead, configuration.prefetchChunks != 1 {
            throw StageError.scheduler("One-chunk lookahead prefetches exactly one chunk")
        }
        let share0 = Double(cut) / Double(geometry.layerCount)
        let share1 = 1 - share0
        guard devices[0].prefillTokensPerSecond > 0, devices[1].prefillTokensPerSecond > 0,
              devices[0].decodeTokensPerSecond > 0, devices[1].decodeTokensPerSecond > 0 else {
            throw StageError.scheduler("Device rates must be positive")
        }
        let prefillStage = [share0 / devices[0].prefillTokensPerSecond, share1 / devices[1].prefillTokensPerSecond]
        let decodeStage = [share0 / devices[0].decodeTokensPerSecond, share1 / devices[1].decodeTokensPerSecond]
        let boundary = geometry.boundaryBytesPerToken
        let tokenHop = link.hopSeconds(bytes: link.tokenFrameBytes)
        let decodeHop = link.hopSeconds(bytes: boundary)
        let chunkHopForTokens: (Int) -> Double = { tokens in link.hopSeconds(bytes: tokens * boundary) }

        struct Progress {
            let request: StageRequest
            let chunkSizes: [Int]
            let chunks: Int
            let decodeSteps: Int
            var admittedAt: Double?
            var stage0ChunksDone = 0
            var stage1ChunksDone = 0
            var stage0DecodeDone = 0
            var stage1DecodeDone = 0
            var stage1ChunksStarted = 0
            var stage0ChunkFinish: [Double] = []
            var stage1ChunkFinish: [Double] = []
            var stage0DecodeFinish: [Double] = []
            var stage1DecodeFinish: [Double] = []
            var firstTokenTime: Double?
            var completionTime: Double?
            var running0 = false
            var running1 = false
        }

        let sorted = requests.sorted { $0.arrivalTime == $1.arrivalTime ? $0.id < $1.id : $0.arrivalTime < $1.arrivalTime }
        var progress: [Progress] = sorted.map { request in
            let chunks = (request.promptTokens + request.chunkTokens - 1) / request.chunkTokens
            var sizes: [Int] = []
            var remaining = request.promptTokens
            for _ in 0..<chunks {
                let tokens = min(request.chunkTokens, remaining)
                sizes.append(tokens)
                remaining -= tokens
            }
            return Progress(request: request, chunkSizes: sizes, chunks: chunks,
                            decodeSteps: request.outputTokens - 1)
        }

        struct Candidate {
            let requestIndex: Int
            let kind: StageScheduledOperationKind
            let index: Int
            let tokens: Int
            let readyTime: Double
            let handoffBytes: Int
        }
        struct Event {
            let time: Double
            let stage: Int
            let requestIndex: Int
            let opKind: StageScheduledOperationKind
            let opIndex: Int
            let tokens: Int
            let readyTime: Double
            let handoffBytes: Int
            let sequence: Int
        }

        func activeCount() -> Int {
            progress.filter { $0.admittedAt != nil && $0.completionTime == nil }.count
        }

        func admitWaiting(at now: Double) {
            while activeCount() < configuration.maxActiveRequests {
                guard let index = progress.indices.first(where: { progress[$0].admittedAt == nil }) else { break }
                guard progress[index].request.arrivalTime <= now + 1e-12 else { break }
                progress[index].admittedAt = max(now, progress[index].request.arrivalTime)
            }
        }

        func stageCandidates(stage: Int, now: Double) -> [Candidate] {
            var result: [Candidate] = []
            for index in progress.indices {
                guard let admittedAt = progress[index].admittedAt, progress[index].completionTime == nil else { continue }
                let p = progress[index]
                if stage == 0 {
                    guard !p.running0 else { continue }
                    let nextChunk = p.stage0ChunksDone
                    if nextChunk < p.chunks, nextChunk - p.stage1ChunksDone <= configuration.prefetchChunks {
                        let ready: Double
                        if nextChunk == 0 {
                            ready = admittedAt
                        } else {
                            ready = max(admittedAt, p.stage0ChunkFinish[nextChunk - 1])
                        }
                        result.append(Candidate(
                            requestIndex: index, kind: .prefillChunk, index: nextChunk,
                            tokens: p.chunkSizes[nextChunk], readyTime: ready,
                            handoffBytes: p.chunkSizes[nextChunk] * boundary))
                    }
                    if p.stage0ChunksDone == p.chunks, p.stage0DecodeDone < p.decodeSteps {
                        let step = p.stage0DecodeDone
                        let tokenReady: Double?
                        if step == 0 {
                            if p.stage1ChunksDone == p.chunks, let first = p.firstTokenTime {
                                tokenReady = first + tokenHop
                            } else {
                                tokenReady = nil
                            }
                        } else if p.stage1DecodeDone >= step {
                            tokenReady = p.stage1DecodeFinish[step - 1] + tokenHop
                        } else {
                            tokenReady = nil
                        }
                        if let tokenReady {
                            var ready = max(admittedAt, tokenReady)
                            if step > 0 { ready = max(ready, p.stage0DecodeFinish[step - 1]) }
                            if let lastChunk = p.stage0ChunkFinish.last { ready = max(ready, lastChunk) }
                            result.append(Candidate(
                                requestIndex: index, kind: .decodeStep, index: step, tokens: 1,
                                readyTime: ready, handoffBytes: boundary))
                        }
                    }
                } else {
                    guard !p.running1 else { continue }
                    let nextChunk = p.stage1ChunksDone
                    if nextChunk < p.chunks, p.stage0ChunksDone > nextChunk {
                        let finish = p.stage0ChunkFinish[nextChunk]
                        let hop = chunkHopForTokens(p.chunkSizes[nextChunk])
                        var ready = finish + hop
                        if nextChunk > 0 { ready = max(ready, p.stage1ChunkFinish[nextChunk - 1]) }
                        if let previousDecode = p.stage1DecodeFinish.last { ready = max(ready, previousDecode) }
                        result.append(Candidate(
                            requestIndex: index, kind: .prefillChunk, index: nextChunk,
                            tokens: p.chunkSizes[nextChunk], readyTime: ready,
                            handoffBytes: p.chunkSizes[nextChunk] * boundary))
                    }
                    if p.stage1ChunksDone == p.chunks, p.stage1DecodeDone < p.decodeSteps,
                       p.stage0DecodeDone > p.stage1DecodeDone {
                        let step = p.stage1DecodeDone
                        let finish = p.stage0DecodeFinish[step]
                        var ready = finish + decodeHop
                        if step > 0 { ready = max(ready, p.stage1DecodeFinish[step - 1]) }
                        result.append(Candidate(
                            requestIndex: index, kind: .decodeStep, index: step, tokens: 1,
                            readyTime: ready, handoffBytes: boundary))
                    }
                }
            }
            return result
        }

        func choose(_ candidates: [Candidate]) -> Candidate? {
            guard !candidates.isEmpty else { return nil }
            switch configuration.priority {
            case .fifo:
                return candidates.min { a, b in
                    let ra = progress[a.requestIndex].request, rb = progress[b.requestIndex].request
                    if ra.arrivalTime != rb.arrivalTime { return ra.arrivalTime < rb.arrivalTime }
                    if a.kind != b.kind { return a.kind == .prefillChunk }
                    return a.index < b.index
                }
            case .oldestReady:
                return candidates.min { a, b in
                    if a.readyTime != b.readyTime { return a.readyTime < b.readyTime }
                    let ra = progress[a.requestIndex].request, rb = progress[b.requestIndex].request
                    if ra.arrivalTime != rb.arrivalTime { return ra.arrivalTime < rb.arrivalTime }
                    if a.kind != b.kind { return a.kind == .prefillChunk }
                    return a.index < b.index
                }
            case .decodeFirst:
                return candidates.min { a, b in
                    if a.kind != b.kind { return a.kind == .decodeStep }
                    if a.readyTime != b.readyTime { return a.readyTime < b.readyTime }
                    let ra = progress[a.requestIndex].request, rb = progress[b.requestIndex].request
                    if ra.arrivalTime != rb.arrivalTime { return ra.arrivalTime < rb.arrivalTime }
                    return a.index < b.index
                }
            }
        }

        var events: [Event] = []
        var operations: [StageScheduledOperation] = []
        var completed = 0
        var now = progress.first?.request.arrivalTime ?? 0
        var sequence = 0
        var maximumPrefetch = 0

        func processCompletions(upTo time: Double) throws {
            while true {
                let due = events.enumerated().filter { $0.element.time <= time + 1e-12 }
                    .min { a, b in
                        if a.element.time != b.element.time { return a.element.time < b.element.time }
                        return a.element.sequence < b.element.sequence
                    }
                guard let offset = due?.offset else { break }
                let event = events.remove(at: offset)
                let index = event.requestIndex
                if event.stage == 0 { progress[index].running0 = false } else { progress[index].running1 = false }
                switch (event.stage, event.opKind) {
                case (0, .prefillChunk):
                    progress[index].stage0ChunksDone += 1
                    progress[index].stage0ChunkFinish.append(event.time)
                case (0, .decodeStep):
                    progress[index].stage0DecodeDone += 1
                    progress[index].stage0DecodeFinish.append(event.time)
                case (1, .prefillChunk):
                    progress[index].stage1ChunksDone += 1
                    progress[index].stage1ChunkFinish.append(event.time)
                    if progress[index].stage1ChunksDone == progress[index].chunks,
                       progress[index].firstTokenTime == nil {
                        progress[index].firstTokenTime = event.time
                        if progress[index].decodeSteps == 0 {
                            progress[index].completionTime = event.time
                            completed += 1
                        }
                    }
                case (1, .decodeStep):
                    progress[index].stage1DecodeDone += 1
                    progress[index].stage1DecodeFinish.append(event.time)
                    if progress[index].stage1DecodeDone == progress[index].decodeSteps,
                       progress[index].stage1ChunksDone == progress[index].chunks {
                        progress[index].completionTime = event.time
                        completed += 1
                    }
                default: break
                }
            }
        }

        func schedule(candidate: Candidate, stage: Int, at time: Double) {
            let tokens = candidate.tokens
            let duration: Double
            if candidate.kind == .prefillChunk {
                duration = Double(tokens) * prefillStage[stage]
            } else {
                duration = decodeStage[stage]
            }
            let finish = time + duration
            if stage == 0 { progress[candidate.requestIndex].running0 = true }
            else {
                progress[candidate.requestIndex].running1 = true
                if candidate.kind == .prefillChunk { progress[candidate.requestIndex].stage1ChunksStarted += 1 }
            }
            operations.append(StageScheduledOperation(
                stage: stage, requestID: progress[candidate.requestIndex].request.id, kind: candidate.kind,
                index: candidate.index, tokens: tokens, readyTime: candidate.readyTime, startTime: time,
                finishTime: finish, handoffBytes: candidate.handoffBytes))
            sequence += 1
            events.append(Event(
                time: finish, stage: stage, requestIndex: candidate.requestIndex, opKind: candidate.kind,
                opIndex: candidate.index, tokens: tokens, readyTime: time, handoffBytes: candidate.handoffBytes,
                sequence: sequence))
        }

        let deadlineIterations = 2_000_000
        var iterations = 0
        while completed < progress.count {
            iterations += 1
            guard iterations <= deadlineIterations else { throw StageError.scheduler("Schedule did not converge") }
            try processCompletions(upTo: now)
            admitWaiting(at: now)
            for stage in 0..<2 {
                let free = stage == 0 ? !progress.contains(where: { $0.running0 }) : !progress.contains(where: { $0.running1 })
                guard free else { continue }
                let readyNow = stageCandidates(stage: stage, now: now).filter { $0.readyTime <= now + 1e-12 }
                if let best = choose(readyNow) {
                    schedule(candidate: best, stage: stage, at: now)
                }
            }
            for p in progress where p.admittedAt != nil && p.completionTime == nil {
                // Chunks whose stage-0 work is finished ahead of the one rank 1
                // is consuming; an in-transit/active chunk is not a prefetch.
                maximumPrefetch = max(maximumPrefetch, max(0, p.stage0ChunksDone - p.stage1ChunksDone - 1))
            }
            if completed == progress.count { break }
            var nextTimes: [Double] = []
            if let eventTime = events.map(\.time).min() { nextTimes.append(eventTime) }
            if let waitingIndex = progress.indices.first(where: { $0 < progress.count && progress[$0].admittedAt == nil }),
               progress[waitingIndex].request.arrivalTime > now + 1e-12 {
                nextTimes.append(progress[waitingIndex].request.arrivalTime)
            }
            for stage in 0..<2 {
                let free = stage == 0 ? !progress.contains(where: { $0.running0 }) : !progress.contains(where: { $0.running1 })
                guard free else { continue }
                let readyTimes = stageCandidates(stage: stage, now: now).map(\.readyTime).filter { $0 > now + 1e-12 }
                if let earliest = readyTimes.min() { nextTimes.append(earliest) }
            }
            guard let next = nextTimes.filter({ $0 > now + 1e-12 }).min() else {
                throw StageError.scheduler("No event or ready operation remains")
            }
            now = next
        }

        let requestsOut = progress.enumerated().map { index, p in
            StageScheduledRequest(
                id: p.request.id, arrivalTime: p.request.arrivalTime,
                admittedTime: p.admittedAt ?? p.request.arrivalTime,
                firstTokenTime: p.firstTokenTime ?? p.completionTime ?? 0,
                completionTime: p.completionTime ?? 0,
                promptTokens: p.request.promptTokens, outputTokens: p.request.outputTokens,
                chunkTokens: p.request.chunkTokens, chunks: p.chunks, decodeSteps: p.decodeSteps,
                firstTokenHandoffBytes: p.chunkSizes.last.map { $0 * boundary } ?? 0,
                decodeHandoffBytes: boundary)
        }
        let makespan = requestsOut.map(\.completionTime).max() ?? 0
        return StageScheduleResult(
            policy: configuration.policy, priority: configuration.priority,
            maxActiveRequests: configuration.maxActiveRequests, prefetchChunks: configuration.prefetchChunks,
            operations: operations.sorted { a, b in
                if a.startTime != b.startTime { return a.startTime < b.startTime }
                if a.stage != b.stage { return a.stage < b.stage }
                return a.requestID < b.requestID
            },
            requests: requestsOut, makespan: makespan, maximumPrefetchChunks: maximumPrefetch)
    }
}

public struct StageRequest: Equatable, Sendable {
    public let id: Int
    public let arrivalTime: Double
    public let promptTokens: Int
    public let outputTokens: Int
    public let chunkTokens: Int

    public init(id: Int, arrivalTime: Double = 0, promptTokens: Int, outputTokens: Int, chunkTokens: Int) {
        self.id = id
        self.arrivalTime = arrivalTime
        self.promptTokens = promptTokens
        self.outputTokens = outputTokens
        self.chunkTokens = chunkTokens
    }
}
