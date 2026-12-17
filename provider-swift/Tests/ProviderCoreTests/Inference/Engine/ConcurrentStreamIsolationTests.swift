// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// `QwenByteTestTokenizer` whose template carries the request's `req-<n>` tag
/// (its own template renders every request as "hi"), so the engine can tell
/// the requests apart.
private struct TaggedTokenizer: MLXLMCommon.Tokenizer {
    let inner = QwenByteTestTokenizer()

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { inner.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        inner.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { inner.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { inner.convertIdToToken(id) }
    var bosToken: String? { inner.bosToken }
    var eosToken: String? { inner.eosToken }
    var unknownToken: String? { inner.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?) throws -> [Int] {
        let described = String(describing: messages)
        let tag = described.range(of: #"req-\d+"#, options: .regularExpression).map { String(described[$0]) } ?? "req-?"
        return QwenByteTestTokenizer.tokens(
            "<|im_start|>user\n\(tag)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n")
    }
}

/// An engine that streams every request on its own task, interleaved with the
/// others (one token every `pace`). Request n writes letter `A + n` (byte
/// token 65 + n), read from its prompt's `req-<n>`. A cancelled request ends
/// `cancelled` with the usage it emitted; the failing request emits two
/// tokens and then fails.
private final class InterleavingEngine: CBv2Engine, @unchecked Sendable {
    struct Record {
        var id: CBv2RequestID
        var maxTokens: Int
        var emitted = 0
        var finish: CBv2FinishReason?
    }

    private let lock = NSLock()
    private var cancelledIDs: Set<CBv2RequestID> = []
    private var records: [Int: Record] = [:]
    let failing: Int
    let pace: UInt64

    init(failing: Int, pace: UInt64 = 2_000_000) {
        self.failing = failing
        self.pace = pace
    }

    func record(_ index: Int) -> Record? { lock.withLock { records[index] } }
    private func isCancelled(_ id: CBv2RequestID) -> Bool { lock.withLock { cancelledIDs.contains(id) } }
    private func update(_ index: Int, _ change: (inout Record) -> Void) {
        lock.withLock { if var record = records[index] { change(&record); records[index] = record } }
    }

    static func index(of prompt: [Int]) -> Int? {
        let text = String(decoding: prompt.flatMap(QwenByteTestTokenizer.piece), as: UTF8.self)
        guard let range = text.range(of: #"req-\d+"#, options: .regularExpression) else { return nil }
        return Int(text[range].dropFirst(4))
    }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let index = Self.index(of: request.promptTokens) ?? -1
        lock.withLock { records[index] = Record(id: request.id, maxTokens: request.maxTokens) }
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        let token = 65 + index
        let fails = index == failing
        let prompt = request.promptTokens.count
        Task {
            var emitted = 0
            var reason = CBv2FinishReason.length
            while emitted < request.maxTokens {
                if isCancelled(request.id) {
                    reason = .cancelled
                    break
                }
                if fails, emitted == 2 {
                    reason = .error("engine fault")
                    break
                }
                continuation.yield(.delta(text: String(decoding: [UInt8(token)], as: UTF8.self), tokens: [token], logprobs: nil))
                emitted += 1
                update(index) { $0.emitted = emitted }
                try? await Task.sleep(nanoseconds: pace)
            }
            let finish = reason
            update(index) { $0.finish = finish }
            continuation.yield(.finished(reason: finish, usage: CBv2Usage(promptTokens: prompt, completionTokens: emitted)))
            continuation.finish()
        }
        return stream
    }

    func cancel(_ id: CBv2RequestID) { lock.withLock { _ = cancelledIDs.insert(id) } }
    func capacity() -> CBv2CapacitySnapshot {
        .init(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: 0, activeTokens: 0)
    }
    func shutdown() async {}
}

/// N concurrent streamed requests through the scheduler and the v2 bridge on
/// one engine, with consumer cancellations and an engine failure interleaved:
/// - no request's frames reach another;
/// - a completed request gets exactly its output, its own usage and `length`;
/// - a consumer that stops reading cancels its engine row, which ends early;
/// - the failure ends only its own request, with an error;
/// - afterwards the bridge holds no request.
/// TESTAUDIT concurrency isolation (item 3), provider side; the engine side
/// (KV release, billing a cancel as streamed) is the SDK's
/// `CBv2ConcurrencyIsolationFuzzTests`.
@Suite("Concurrent streams stay isolated through the scheduler and the bridge")
struct ConcurrentStreamIsolationTests {
    private static let modelID = "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp"
    private static let tokenizer = TokenizerHandle(TaggedTokenizer())

    struct Outcome: Sendable {
        var text = ""
        var info: ServerGenerationInfo?
        var failed = false
    }

    @Test(arguments: [1, 2, 3, 4])
    func streamsStayIsolated(seed: Int) async throws {
        let count = 8
        let failing = seed % count
        let cancelling: Set<Int> = [(failing + 1) % count, (failing + 4) % count]
        // Distinct budgets; a cancelled request's is long enough that its cancel lands mid-stream.
        let budgets = (0 ..< count).map { cancelling.contains($0) ? 60 : 6 + ($0 * 5 + seed) % 17 }
        let engine = InterleavingEngine(failing: failing)
        let bridge = EngineV2Bridge(engine: engine, modelId: Self.modelID, tokenizer: Self.tokenizer,
            eosTokenIds: [248046, 248044], defaultMaxTokens: 64, maxConcurrentRequests: count)
        let id = Self.modelID
        let tokenizer = Self.tokenizer
        let scheduler = MultiModelBatchSchedulerEngine(registryProvider: {
            [id: .init(tokenizer: tokenizer, modelType: "qwen3_5", engineV2Bridge: bridge)]
        })

        let outcomes = await withTaskGroup(of: (Int, Outcome).self) { group in
            for index in 0 ..< count {
                let body = #"{"model":"\#(id)","messages":[{"role":"user","content":"req-\#(index)"}],"max_tokens":\#(budgets[index])}"#
                let stopsAfter: Int? = cancelling.contains(index) ? 2 : nil
                group.addTask {
                    var outcome = Outcome()
                    do {
                        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(body.utf8))
                        var seen = 0
                        for try await event in try await scheduler.streamChatCompletion(request: request) {
                            switch event {
                            case .content(let text):
                                outcome.text += text
                                seen += 1
                            case .parsed(let parsed):
                                outcome.text += parsed.content + (parsed.reasoningContent ?? "")
                                seen += 1
                            case .info(let info):
                                outcome.info = info
                            default:
                                break
                            }
                            if let stopsAfter, seen >= stopsAfter { break }
                        }
                    } catch {
                        outcome.failed = true
                    }
                    return (index, outcome)
                }
            }
            var results = [Outcome](repeating: Outcome(), count: count)
            for await (index, outcome) in group { results[index] = outcome }
            return results
        }

        for (index, outcome) in outcomes.enumerated() {
            let letter = Character(UnicodeScalar(UInt8(65 + index)))
            let letters = outcome.text.filter { ("A" ... "H").contains($0) }
            let note = "seed \(seed) request \(index)"
            #expect(letters.allSatisfy { $0 == letter }, "only its own frames (\(note)): \(outcome.text)")
            let record = try #require(engine.record(index), "the engine saw request \(index) (\(note))")
            if index == failing {
                #expect(outcome.failed, "\(note)")
            } else if cancelling.contains(index) {
                #expect(!outcome.failed, "\(note)")
                var finished = engine.record(index)?.finish
                for _ in 0 ..< 400 where finished == nil {
                    try await Task.sleep(nanoseconds: 5_000_000)
                    finished = engine.record(index)?.finish
                }
                let final = try #require(engine.record(index))
                #expect(final.finish == .cancelled, "the consumer's stop cancels its engine row (\(note))")
                #expect(final.emitted < budgets[index], "the row ended early (\(note)): \(final.emitted)")
            } else {
                #expect(!outcome.failed, "\(note)")
                #expect(record.maxTokens == budgets[index], "\(note)")
                #expect(String(letters) == String(repeating: letter, count: budgets[index]), "\(note)")
                #expect(outcome.info?.completionTokens == budgets[index], "usage is its own (\(note))")
                #expect(outcome.info?.stopReason == "length", "\(note)")
            }
        }
        var active = await bridge.activeRequestCount()
        for _ in 0 ..< 400 where active != 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
            active = await bridge.activeRequestCount()
        }
        #expect(active == 0, "the bridge holds no request afterwards (seed \(seed))")
        await bridge.shutdown()
    }
}

/// The same interleaving one layer down: requests submitted straight to the v2
/// bridge, so the consumer keeps reading after its cancel and sees what the
/// provider bills (the bridge's `.info` usage, which `ProviderLoop` signs):
/// - every request's chunks are its own letter;
/// - a completed request bills exactly its budget, with no error;
/// - a request cancelled through the bridge mid-stream bills exactly the
///   tokens it streamed (one token a chunk here), then ends `request cancelled`;
/// - the failing request ends with its own error and bills nothing (the
///   bridge's failure framing);
/// - afterwards the bridge holds no request.
@Suite("Concurrent bridge requests bill only what each one streamed")
struct ConcurrentBridgeBillingTests {
    private static let tokenizer = TokenizerHandle(TaggedTokenizer())

    struct Recorded: Sendable {
        var letters = ""
        var chunks = 0
        var infos: [(prompt: Int, completion: Int)] = []
        var errors: [String] = []
    }

    private static func request(_ index: Int, maxTokens: Int) -> ChatCompletionRequest {
        ChatCompletionRequest(
            model: "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp",
            messages: [ChatMessage(role: "user", content: "req-\(index)")],
            temperature: nil,
            top_p: nil,
            top_k: nil,
            max_tokens: maxTokens,
            repetition_penalty: nil,
            presence_penalty: nil,
            frequency_penalty: nil,
            stop: nil,
            seed: nil,
            user: nil,
            prompt_cache_key: nil,
            logit_bias: nil,
            logprobs: nil,
            top_logprobs: nil
        )
    }

    @Test(arguments: [1, 2, 3])
    func eachRequestBillsWhatItStreamed(seed: Int) async throws {
        let count = 8
        let failing = (seed * 3) % count
        let cancelling: Set<Int> = [(failing + 2) % count, (failing + 5) % count]
        let budgets = (0 ..< count).map { cancelling.contains($0) ? 60 : 5 + ($0 * 3 + seed) % 13 }
        let engine = InterleavingEngine(failing: failing)
        let bridge = EngineV2Bridge(engine: engine, modelId: "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp",
            tokenizer: Self.tokenizer, eosTokenIds: [248046, 248044], defaultMaxTokens: 64,
            maxConcurrentRequests: count)

        let recorded = await withTaskGroup(of: (Int, Recorded).self) { group in
            for index in 0 ..< count {
                let request = Self.request(index, maxTokens: budgets[index])
                let requestID = "iso-\(seed)-\(index)"
                let cancelsAfter: Int? = cancelling.contains(index) ? 2 : nil
                group.addTask {
                    var recorded = Recorded()
                    var cancelled = false
                    for await event in await bridge.submit(request: request, requestId: requestID) {
                        switch event {
                        case .chunk(let text):
                            recorded.letters += text.filter { ("A" ... "H").contains($0) }
                            recorded.chunks += 1
                            if let cancelsAfter, !cancelled, recorded.chunks >= cancelsAfter {
                                cancelled = true
                                await bridge.cancel(requestId: requestID)
                            }
                        case .info(let prompt, let completion, _, _):
                            recorded.infos.append((prompt, completion))
                        case .error(let message):
                            recorded.errors.append(message)
                        case .terminal(let cause, let message, _, _):
                            recorded.errors.append("terminal \(cause.rawValue): \(message)")
                        case .logprobs:
                            break
                        }
                    }
                    return (index, recorded)
                }
            }
            var results = [Recorded](repeating: Recorded(), count: count)
            for await (index, value) in group { results[index] = value }
            return results
        }

        for (index, value) in recorded.enumerated() {
            let letter = Character(UnicodeScalar(UInt8(65 + index)))
            let note = "seed \(seed) request \(index)"
            #expect(value.letters.allSatisfy { $0 == letter }, "only its own chunks (\(note)): \(value.letters)")
            if index == failing {
                #expect(value.errors == ["engine fault"], "\(note)")
                #expect(value.infos.isEmpty, "a failure bills nothing (\(note)): \(value.infos)")
                #expect(value.letters.count <= 2, "\(note)")
            } else if cancelling.contains(index) {
                #expect(value.errors == ["request cancelled"], "\(note)")
                #expect(value.infos.count == 1, "\(note)")
                #expect(value.infos.first?.completion == value.letters.count,
                    "billed exactly what it streamed (\(note)): \(value.infos) for \(value.letters.count) tokens")
                #expect(value.letters.count >= 2 && value.letters.count < budgets[index], "ended early (\(note))")
                #expect(engine.record(index)?.finish == .cancelled, "\(note)")
            } else {
                #expect(value.errors.isEmpty, "\(note)")
                #expect(value.letters == String(repeating: letter, count: budgets[index]), "\(note)")
                #expect(value.infos.count == 1 && value.infos.first?.completion == budgets[index],
                    "billed its budget (\(note)): \(value.infos)")
            }
        }
        var active = await bridge.activeRequestCount()
        for _ in 0 ..< 400 where active != 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
            active = await bridge.activeRequestCount()
        }
        #expect(active == 0, "the bridge holds no request afterwards (seed \(seed))")
        await bridge.shutdown()
    }
}
