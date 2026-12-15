import Foundation
import MLX
import MLXLMCommon
import MLXNN
import Testing

@testable import ProviderCore

@Suite("Engine v2 token id bounds")
struct EngineV2TokenIDBoundsTests {
    private static let rows = 128

    private static func tables(rows: Int = rows, logits: Int = rows) -> CBv2TokenTables {
        CBv2TokenTables(directRowCounts: [rows], logitsWidth: logits)
    }

    // MARK: Model load

    @Test("a 128-row table admits ids up to 127 and a logits width of 128")
    func accepted() throws {
        #expect(try EngineV2TokenIDBounds.validate(tokenizerIDs: 0 ... 127, tables: Self.tables()) == 128)
        #expect(try EngineV2TokenIDBounds.validate(tokenizerIDs: nil, tables: Self.tables(logits: 1)) == 128)
    }

    @Test("a 128-row table refuses id 128, a negative id, 129 logits and no logits")
    func refused() {
        #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 128, rows: 128)) {
            try EngineV2TokenIDBounds.validate(tokenizerIDs: 0 ... 128, tables: Self.tables())
        }
        #expect(throws: EngineV2TokenIDBounds.Refusal.negativeTokenID) {
            try EngineV2TokenIDBounds.validate(tokenizerIDs: -1 ... 5, tables: Self.tables())
        }
        #expect(throws: EngineV2TokenIDBounds.Refusal.logitsWidth(width: 129, rows: 128)) {
            try EngineV2TokenIDBounds.validate(tokenizerIDs: 0 ... 5, tables: Self.tables(logits: 129))
        }
        #expect(throws: EngineV2TokenIDBounds.Refusal.logitsWidth(width: 0, rows: 128)) {
            try EngineV2TokenIDBounds.validate(tokenizerIDs: 0 ... 5, tables: Self.tables(logits: 0))
        }
        #expect(throws: EngineV2TokenIDBounds.Refusal.noTokenTable) {
            try EngineV2TokenIDBounds.validate(tokenizerIDs: 0 ... 5, tables: nil)
        }
    }

    @Test("the smallest directly indexed table bounds every id")
    func smallestTable() {
        let tables = CBv2TokenTables(directRowCounts: [256, 128], logitsWidth: 128)
        #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 200, rows: 128)) {
            try EngineV2TokenIDBounds.validate(tokenizerIDs: 0 ... 200, tables: tables)
        }
    }

    @Test("the loaded model's own tables are checked: 129 logits over 128 rows is refused")
    func loadedModel() throws {
        let directory = try Self.tokenizerDirectory(vocab: 127)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: 128), modelDirectory: directory) == 128)
        #expect(try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), modelDirectory: nil) == 128)
        #expect(throws: EngineV2TokenIDBounds.Refusal.logitsWidth(width: 129, rows: 128)) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: 129), modelDirectory: directory)
        }
        #expect(throws: EngineV2TokenIDBounds.Refusal.noTokenTable) {
            try EngineV2TokenIDBounds.validateLoadedModel(Linear(4, 4), modelDirectory: directory)
        }
    }

    @Test("Nemotron Super checks the tokenizer files of the directory it loaded from", .timeLimit(.minutes(1)))
    func nemotronSuperReadsTokenizer() async throws {
        let budget = GlobalKVCacheBudget(capFraction: 1, activationReserveBytes: 0,
            memorySnapshot: { .init(total: 8 << 30, active: 0, cache: 0, systemAvailable: .max) })
        func owner(largestID: Int) async throws -> (NemotronSuperLocalBridgeBuilder.Owner, PendingModelLoadLease) {
            let directory = try Self.tokenizerDirectory(vocab: largestID)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (installed, construction, _) = try SuperInstalledFixture().make()
            let lease = try #require(await budget.claimPendingLoad(requestID: "super-bounds-\(largestID)",
                weightBytes: UInt64(installed.receipt.payloadBytes), minimumKVBytes: 2 << 30))
            do {
                let owner = try await NemotronSuperLocalBridgeBuilder.make(installed: installed,
                    tokenizer: TokenizerHandle(SuperTokenTextTokenizer()), eosTokenIDs: [],
                    sizing: .init(weightsBytes: installed.receipt.payloadBytes, fp16KVBytesPerToken: 64,
                        maxContextLength: 64, defaultMaxTokens: 2),
                    kvBytesCapacity: 2 << 30, kvBudget: budget, loadLease: lease,
                    construction: construction, environment: [:], modelDirectory: directory)
                return (owner, lease)
            } catch {
                installed.closeAfterRetirement()
                #expect(await budget.finishPendingLoad(lease))
                throw error
            }
        }
        // The fixture's language model has 32 embedding rows.
        await #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 32, rows: 32)) {
            _ = try await owner(largestID: 32)
        }
        let (accepted, lease) = try await owner(largestID: 31)
        try await accepted.closeAfterDrain()
        #expect(await budget.finishPendingLoad(lease))
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    // MARK: Tokenizer files

    @Test("a vocabulary, added tokens and the added-token decoder all count")
    func tokenizerIDs() throws {
        let plain = try Self.tokenizerDirectory(vocab: 127)
        defer { try? FileManager.default.removeItem(at: plain) }
        #expect(try EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: plain) == 0 ... 127)

        let added = try Self.tokenizerDirectory(vocab: 100, addedToken: 128)
        defer { try? FileManager.default.removeItem(at: added) }
        #expect(try EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: added) == 0 ... 128)
        #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 128, rows: 128)) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), modelDirectory: added)
        }

        let addedFile = try Self.tokenizerDirectory(vocab: 100, extraFiles: ["added_tokens.json": #"{"<x>": 128}"#])
        defer { try? FileManager.default.removeItem(at: addedFile) }
        #expect(try EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: addedFile) == 0 ... 128)

        let decoder = try Self.tokenizerDirectory(
            vocab: 100, extraFiles: ["tokenizer_config.json": #"{"added_tokens_decoder": {"-1": {}}}"#])
        defer { try? FileManager.default.removeItem(at: decoder) }
        #expect(try EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: decoder) == -1 ... 100)
    }

    @Test("a unigram vocabulary lists its pieces in id order")
    func unigram() throws {
        let directory = try Self.directory(files: [
            "tokenizer.json": #"{"model": {"type": "Unigram", "vocab": [["a", 0.0], ["b", -1.0], ["c", -2.0]]}}"#,
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: directory) == 0 ... 2)
    }

    @Test("a missing or malformed tokenizer is refused")
    func unreadable() throws {
        let missing = try Self.directory(files: [:])
        defer { try? FileManager.default.removeItem(at: missing) }
        #expect(throws: EngineV2TokenIDBounds.Refusal.unreadableTokenizer("tokenizer.json is missing")) {
            try EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: missing)
        }
        let fractional = try Self.directory(files: ["tokenizer.json": #"{"model": {"vocab": {"a": 1.5}}}"#])
        defer { try? FileManager.default.removeItem(at: fractional) }
        #expect(throws: EngineV2TokenIDBounds.Refusal.unreadableTokenizer("a token id is not an integer")) {
            try EngineV2TokenIDBounds.tokenizerIDs(modelDirectory: fractional)
        }
    }

    // MARK: Bridge admission

    @Test(
        "the bridge refuses a negative id, the first id past the table and an id past Int32 before the engine",
        arguments: [-1, 128, Int(Int32.max) + 1])
    func bridgeRefusal(id: Int) async throws {
        let engine = PrefillScriptEngine()
        let bridge = Self.bridge(engine: engine)
        await #expect(throws: CBv2TokenIDOutOfRange(position: 1, limit: 128)) {
            _ = try await bridge.submitTokenized(
                promptTokens: [5, id], request: Self.request, requestId: "bounds-\(id)",
                firstContentDeadline: nil)
        }
        #expect(engine.ordinarySubmissionCount == 0)
        #expect(engine.deadlineRequestIDs.isEmpty)
        await bridge.shutdown()
    }

    @Test("the bridge submits the table's last id")
    func bridgeAdmitsLastRow() async throws {
        let engine = PrefillScriptEngine()
        let bridge = Self.bridge(engine: engine)
        let stream = try await bridge.submitTokenized(
            promptTokens: [5, 127], request: Self.request, requestId: "bounds-127", firstContentDeadline: nil)
        let drain = Task { for await _ in stream {} }
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.continuations.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let continuation = try #require(engine.continuations.first)
        continuation.yield(.finished(reason: .length, usage: .init(promptTokens: 2, completionTokens: 0)))
        continuation.finish()
        await drain.value
        #expect(engine.ordinarySubmissionCount == 1)
        await bridge.shutdown()
    }

    // MARK: Cluster pair

    @Test("the cluster pair's bridge bounds ids by the pair's vocabulary before its owner reserves")
    func clusterBridgeBound() async throws {
        let owner = DistributedTestOwner()
        let bridge = try DistributedEngineFactory.makeBridge(owner: owner, expectedIdentity: owner.identity,
            profile: distributedTestProfile(), tokenizer: TokenizerHandle(DistributedTestTokenizer()), eosTokenIDs: [99])
        #expect(bridge.tokenIDLimit == 100)
        await #expect(throws: CBv2TokenIDOutOfRange(position: 1, limit: 100)) {
            _ = try await bridge.submitTokenized(
                promptTokens: [5, 100], request: Self.request, requestId: "pair-bounds", firstContentDeadline: nil)
        }
        #expect(owner.reserveCount == 0)
        await bridge.shutdown()
    }

    @Test("the cluster pair's pinned tokenizer must fit the pair's vocabulary, added tokens included")
    func clusterTokenizerFit() throws {
        let fits = try Self.tokenizerDirectory(vocab: 98, addedToken: 99)
        defer { try? FileManager.default.removeItem(at: fits) }
        try DistributedInstalledModel.requireTokenizerFits(modelDirectory: fits, vocabularySize: 100)
        let beyond = try Self.tokenizerDirectory(vocab: 98, addedToken: 100)
        defer { try? FileManager.default.removeItem(at: beyond) }
        #expect(throws: ClusterConfigurationError.self) {
            try DistributedInstalledModel.requireTokenizerFits(modelDirectory: beyond, vocabularySize: 100)
        }
    }

    // MARK: Fixtures

    private static let request = ChatCompletionRequest(
        model: "token-bounds", messages: [.init(role: "user", content: "fixture")])

    private static func bridge(engine: PrefillScriptEngine) -> EngineV2Bridge {
        EngineV2Bridge(
            engine: engine, modelId: "token-bounds",
            tokenizer: TokenizerHandle(CancelledPrefixTokenizer(prompt: [5])), eosTokenIds: [],
            tokenTableRowCount: rows)
    }

    private static func tokenizerDirectory(
        vocab largest: Int, addedToken: Int? = nil, extraFiles: [String: String] = [:]
    ) throws -> URL {
        let vocab = (0 ... largest).map { "\"t\($0)\": \($0)" }.joined(separator: ", ")
        let added = addedToken.map { #"[{"id": \#($0), "content": "<x>", "special": true}]"# } ?? "[]"
        var files = extraFiles
        files["tokenizer.json"] = #"{"model": {"type": "BPE", "vocab": {\#(vocab)}}, "added_tokens": \#(added)}"#
        return try directory(files: files)
    }

    private static func directory(files: [String: String]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("token-bounds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, contents) in files {
            try Data(contents.utf8).write(to: directory.appendingPathComponent(name))
        }
        return directory
    }
}

private final class TinyTables: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "embed_tokens_per_layer") var perLayer: Embedding
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    init(head: Int?) {
        _embedTokens.wrappedValue = Embedding(embeddingCount: 128, dimensions: 4)
        _perLayer.wrappedValue = Embedding(embeddingCount: 16, dimensions: 4)
        _lmHead.wrappedValue = head.map { Linear(4, $0, bias: false) }
    }
}
