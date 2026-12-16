import Foundation
import Hub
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
        let stated = StatedIDs(ids: 0 ... 127)
        #expect(try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: 128), tokenizer: stated) == 128)
        #expect(try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), tokenizer: nil) == 128)
        #expect(throws: EngineV2TokenIDBounds.Refusal.logitsWidth(width: 129, rows: 128)) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: 129), tokenizer: stated)
        }
        #expect(throws: EngineV2TokenIDBounds.Refusal.noTokenTable) {
            try EngineV2TokenIDBounds.validateLoadedModel(Linear(4, 4), tokenizer: stated)
        }
        #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 128, rows: 128)) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), tokenizer: StatedIDs(ids: 0 ... 128))
        }
    }

    @Test("Nemotron Super checks the ids its tokenizer states", .timeLimit(.minutes(1)))
    func nemotronSuperChecksTokenizer() async throws {
        let budget = GlobalKVCacheBudget(capFraction: 1, activationReserveBytes: 0,
            memorySnapshot: { .init(total: 8 << 30, active: 0, cache: 0, systemAvailable: .max) })
        func owner(largestID: Int) async throws -> (NemotronSuperLocalBridgeBuilder.Owner, PendingModelLoadLease) {
            let (installed, construction, _) = try SuperInstalledFixture().make()
            let lease = try #require(await budget.claimPendingLoad(requestID: "super-bounds-\(largestID)",
                weightBytes: UInt64(installed.receipt.payloadBytes), minimumKVBytes: 2 << 30))
            do {
                let owner = try await NemotronSuperLocalBridgeBuilder.make(installed: installed,
                    tokenizer: TokenizerHandle(StatedIDs(SuperTokenTextTokenizer(), ids: 0 ... largestID)),
                    eosTokenIDs: [],
                    sizing: .init(weightsBytes: installed.receipt.payloadBytes, fp16KVBytesPerToken: 64,
                        maxContextLength: 64, defaultMaxTokens: 2),
                    kvBytesCapacity: 2 << 30, kvBudget: budget, loadLease: lease,
                    construction: construction, environment: [:])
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

    // MARK: Tokenizer files, as the loaded tokenizer reads them

    @Test("a vocabulary, added tokens and the added-token decoder all count")
    func tokenizerIDs() async throws {
        #expect(try await Self.assigned(Self.bpe(largest: 127)) == 0 ... 127)
        let added = try await Self.loaded(Self.bpe(largest: 100, added: Self.addedToken(128)))
        #expect(try Self.assigned(added) == 0 ... 128)
        #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 128, rows: 128)) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), tokenizer: added)
        }
        let decoder = try await Self.assigned(Self.bpe(largest: 100),
            tokenizerConfig: #"{"tokenizer_class": "GPT2Tokenizer", "added_tokens_decoder": {"130": {}}}"#)
        #expect(decoder == 0 ... 130)
    }

    @Test("added tokens under the camelCase key the runtime reads first are the ones checked")
    func camelCaseAddedTokens() async throws {
        let tokenizer = try await Self.loaded(Self.bpe(largest: 100, added: "[]",
            extra: #", "addedTokens": \#(Self.addedToken(200))"#))
        #expect(tokenizer.convertTokenToId("<x>") == 200)
        #expect(try Self.assigned(tokenizer) == 0 ... 200)
        #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 200, rows: 128)) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), tokenizer: tokenizer)
        }
    }

    @Test("Qwen4's data tokenizer clears added tokens under both spellings the runtime reads")
    func qwen4DataTokenizerClearsBothSpellings() {
        let data = Qwen4NativeChatEncoding.dataTokenizerData(Config([
            "addedTokens": [["id": 200, "content": "<x>"]], "added_tokens": [["id": 201, "content": "<y>"]],
        ] as [NSString: Any]))
        #expect(data["addedTokens"].array()?.isEmpty == true)
        #expect(data["added_tokens"].array()?.isEmpty == true)
    }

    @Test("a unigram tokenizer decodes nothing for an id past its pieces, and refuses an unknown piece past them")
    func unigram() async throws {
        let tokenizer = try await Self.loaded(Self.unigram(unknown: 0),
            tokenizerConfig: #"{"tokenizer_class": "T5Tokenizer"}"#)
        #expect(try Self.assigned(tokenizer) == 0 ... 2)
        // Logits wider than the vocabulary can sample ids 3 and up.
        #expect(tokenizer.decode(tokenIds: [1, 2, 3, 1 << 20, -1], skipSpecialTokens: false)
            == tokenizer.decode(tokenIds: [1, 2], skipSpecialTokens: false))
        #expect(tokenizer.convertIdToToken(3) == nil)
        await #expect(throws: EngineV2TokenIDBounds.Refusal.unreadableTokenizer(
            "the unknown piece is outside the vocabulary")) {
            _ = try await Self.loaded(Self.unigram(unknown: 3), tokenizerConfig: #"{"tokenizer_class": "T5Tokenizer"}"#)
        }
    }

    @Test("a non-integer tokenizer id is refused")
    func unreadable() async throws {
        let fractional = try await Self.loaded(#"{"model": {"type": "BPE", "vocab": {"a": 1.5}, "merges": []}}"#)
        #expect(throws: EngineV2TokenIDBounds.Refusal.unreadableTokenizer("a token id is not an integer")) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), tokenizer: fractional)
        }
    }

    // MARK: Config files

    @Test("config token ids are read at any depth and in arrays, by key suffix")
    func configTokenIDs() throws {
        let config = #"""
            {"pad_token_id": null, "eos_token_id": [1, 7], "vocab_size": 999999,
             "text_config": {"image_token_index": 9, "layers": [{"sep_token_id": 40}]},
             "suppress_tokens": [500000], "forced_decoder_ids": [[1, 2]], "begin_token_ids": []}
            """#
        #expect(try EngineV2TokenIDBounds.configTokenIDs(Data(config.utf8), file: "config.json") == 1 ... 40)
        #expect(try EngineV2TokenIDBounds.configTokenIDs(Data(#"{"a": 1}"#.utf8), file: "config.json") == nil)
    }

    @Test("a config token id that is not a non-negative Int32 integer is refused",
          arguments: ["-1", "1.5", "1.0", "1e3", "true", #""1""#, "{}", "[1, null]", "[[1]]", "2147483648",
                     "18446744073709551615", "99999999999999999999999"])
    func configTokenIDRefused(value: String) {
        #expect(throws: EngineV2TokenIDBounds.Refusal.invalidConfigTokenID(
            "config.json text_config.pad_token_id is not a non-negative Int32 integer")) {
            try EngineV2TokenIDBounds.configTokenIDs(
                Data(#"{"text_config": {"pad_token_id": \#(value)}}"#.utf8), file: "config.json")
        }
    }

    @Test("the tokenizer states config.json's and generation_config.json's token ids too")
    func loadedConfigTokenIDs() async throws {
        let config = try await Self.loaded(Self.bpe(largest: 100),
            config: #"{"text_config": {"pad_token_id": 300}}"#)
        #expect(throws: EngineV2TokenIDBounds.Refusal.tokenIDBeyondTable(largest: 300, rows: 128)) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), tokenizer: config)
        }
        let generation = try await Self.loaded(Self.bpe(largest: 100),
            extraFiles: ["generation_config.json": #"{"eos_token_id": [1, -1]}"#])
        #expect(throws: EngineV2TokenIDBounds.Refusal.invalidConfigTokenID(
            "generation_config.json eos_token_id is not a non-negative Int32 integer")) {
            try EngineV2TokenIDBounds.validateLoadedModel(TinyTables(head: nil), tokenizer: generation)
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
    func clusterTokenizerFit() async throws {
        let fits = try await Self.loaded(Self.bpe(largest: 98, added: Self.addedToken(99)))
        try DistributedInstalledModel.requireTokenizerFits(fits, vocabularySize: 100)
        let beyond = try await Self.loaded(Self.bpe(largest: 98, added: Self.addedToken(100)))
        #expect(throws: ClusterConfigurationError.self) {
            try DistributedInstalledModel.requireTokenizerFits(beyond, vocabularySize: 100)
        }
        #expect(throws: ClusterConfigurationError.self) {
            try DistributedInstalledModel.requireTokenizerFits(DistributedTestTokenizer(), vocabularySize: 100)
        }
        // A wrapper over a tokenizer that states nothing states nothing too.
        #expect(throws: ClusterConfigurationError.self) {
            try DistributedInstalledModel.requireTokenizerFits(
                GLM5NextThinkingTokenizer(base: GLMVisibilityTokenizer()), vocabularySize: 100)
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

    private static func bpe(largest: Int, added: String = "[]", extra: String = "") -> String {
        let vocab = (0 ... largest).map { "\"t\($0)\": \($0)" }.joined(separator: ", ")
        return #"{"model": {"type": "BPE", "vocab": {\#(vocab)}, "merges": []}, "added_tokens": \#(added)\#(extra)}"#
    }

    private static func unigram(unknown: Int) -> String {
        #"{"model": {"type": "Unigram", "unk_id": \#(unknown), "vocab": [["<unk>", 0.0], ["a", -1.0], ["b", -2.0]]}}"#
    }

    private static func addedToken(_ id: Int) -> String {
        #"[{"id": \#(id), "content": "<x>", "special": true}]"#
    }

    /// `tokenizerJSON` loaded as the provider loads every tokenizer.
    private static func loaded(
        _ tokenizerJSON: String, tokenizerConfig: String = #"{"tokenizer_class": "GPT2Tokenizer"}"#,
        config: String = "{}", extraFiles: [String: String] = [:]
    ) async throws -> any MLXLMCommon.Tokenizer {
        var files = extraFiles
        files["tokenizer.json"] = tokenizerJSON
        files["tokenizer_config.json"] = tokenizerConfig
        files["config.json"] = config
        let directory = try directory(files: files)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await LocalTokenizerLoader(environment: [:]).load(from: directory)
    }

    private static func assigned(
        _ tokenizerJSON: String, tokenizerConfig: String = #"{"tokenizer_class": "GPT2Tokenizer"}"#
    ) async throws -> ClosedRange<Int>? {
        try assigned(await loaded(tokenizerJSON, tokenizerConfig: tokenizerConfig))
    }

    private static func assigned(_ tokenizer: any MLXLMCommon.Tokenizer) throws -> ClosedRange<Int>? {
        try #require((tokenizer as? any EngineV2AssignedTokenIDs)?.assignedTokenIDs).get()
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

/// A tokenizer that states `ids`, as the provider's loaded tokenizers do.
private struct StatedIDs: MLXLMCommon.Tokenizer, EngineV2AssignedTokenIDs {
    let base: any MLXLMCommon.Tokenizer
    let ids: ClosedRange<Int>

    init(_ base: any MLXLMCommon.Tokenizer = StubBridgeTokenizer(), ids: ClosedRange<Int>) {
        self.base = base
        self.ids = ids
    }

    var assignedTokenIDs: Result<ClosedRange<Int>?, EngineV2TokenIDBounds.Refusal>? { .success(ids) }
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        base.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }
    var bosToken: String? { base.bosToken }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { base.unknownToken }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try base.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
