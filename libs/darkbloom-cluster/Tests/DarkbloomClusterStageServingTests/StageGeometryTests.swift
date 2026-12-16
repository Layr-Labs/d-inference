import Testing
@testable import DarkbloomClusterStageServing

@Suite("Stage geometry and memory quotes")
struct StageGeometryTests {
    @Test func qwen4GeometryMatchesPublishedAndServedFacts() {
        let geometry = StageModelGeometry.qwen4MoE35BA3B
        #expect(geometry.layerCount == 40)
        #expect(geometry.hiddenSize == 2048)
        #expect(geometry.residualStreams == 4)
        #expect(geometry.boundaryBytesPerToken == 16_384)
        #expect(geometry.layerKinds.filter { $0 == .sparseAttention }.count == 10)
        #expect(geometry.layerKinds.filter { $0 == .gatedDeltaNet }.count == 30)
        #expect(geometry.layerKinds[3] == .sparseAttention)
        #expect(geometry.layerKinds[39] == .sparseAttention)
        // K+V (2 x 256 x 2 x 2) plus the 344-byte QSA indexer sidecar.
        #expect(geometry.layerKVBytesPerToken[3] == 2392)
        #expect(geometry.layerKVBytesPerToken[0] == 0)
        // GDN: 3 x 8,192 convolution elements in bf16 plus 32 x 128 x 128 f32 state.
        #expect(geometry.layerFixedStateBytes[0] == 49_152 + 2_097_152)
        #expect(geometry.layerFixedStateBytes[3] == 0)
        #expect(geometry.totalFixedStateBytes == 30 * 2_146_304)
        #expect(geometry.maximumContextTokens == 1_048_576)
    }

    @Test func gemma4GeometryMatchesRegisteredLattice() {
        let geometry = StageModelGeometry.gemma4_26B
        #expect(geometry.layerCount == 30)
        #expect(geometry.hiddenSize == 2816)
        #expect(geometry.residualStreams == 1)
        #expect(geometry.boundaryBytesPerToken == 5_632)
        #expect(geometry.layerKinds.filter { $0 == .fullAttention }.count == 5)
        #expect(geometry.layerKinds.filter { $0 == .slidingAttention }.count == 25)
        #expect(geometry.layerKinds[5] == .fullAttention)
        #expect(geometry.layerKVBytesPerToken[5] == 4096)
        #expect(geometry.layerKVBytesPerToken[0] == 8192)
        #expect(geometry.layerKVBytes(layer: 0, contextTokens: 8192) == 8192 * 1024)
        #expect(geometry.layerKVBytes(layer: 5, contextTokens: 8192) == 4096 * 8192)
        #expect(geometry.totalWeightBytes == 16_819_251_260)
    }

    @Test func splitQuoteBalancesRanksAndOnlyRefusesBadCuts() throws {
        let geometry = StageModelGeometry.qwen4MoE35BA3B
        let quote = try geometry.quote(cut: 20, contextTokens: 131_072)
        #expect(quote.ranks.count == 2)
        #expect(quote.ranks[0].layers == 0..<20)
        #expect(quote.ranks[1].layers == 20..<40)
        #expect(quote.ranks[0].weightBytes == geometry.leadingWeightBytes
            + geometry.layerWeightBytes[0..<20].reduce(0, +))
        #expect(quote.ranks[1].weightBytes == geometry.trailingWeightBytes
            + geometry.layerWeightBytes[20..<40].reduce(0, +))
        #expect(quote.ranks[0].stateBytes == geometry.stateBytes(layers: 0..<20, contextTokens: 131_072))
        #expect(quote.ranks.reduce(0) { $0 + $1.totalBytes }
            == geometry.totalWeightBytes + geometry.stateBytes(layers: 0..<40, contextTokens: 131_072))
        #expect(throws: StageError.self) { _ = try geometry.quote(cut: 0, contextTokens: 1) }
        #expect(throws: StageError.self) { _ = try geometry.quote(cut: 40, contextTokens: 1) }
    }

    @Test func balancedCutSplitsQwen4StateWithoutDependingOnContextEndpoint() throws {
        let geometry = StageModelGeometry.qwen4MoE35BA3B
        let cut = try #require(geometry.balancedCut(contextTokens: 131_072))
        #expect((19...21).contains(cut))
        let quote = try geometry.quote(cut: cut, contextTokens: 131_072)
        #expect(abs(quote.ranks[0].totalBytes - quote.ranks[1].totalBytes) < 256 * 1024 * 1024)

        let gemmaCut = try #require(StageModelGeometry.gemma4_26B.balancedCut(contextTokens: 131_072))
        #expect((14...16).contains(gemmaCut))
    }

    @Test func pairPoolsMemoryForContextBeyondOneMac() throws {
        let geometry = StageModelGeometry.qwen4MoE35BA3B
        let workspace = 2_000_000_000
        let soloStateAt200k = geometry.stateBytes(layers: 0..<40, contextTokens: 200_000)
        let soloAvailable = geometry.totalWeightBytes + soloStateAt200k + workspace
        let soloDevice = StageDeviceProfile(
            name: "solo", prefillTokensPerSecond: 8300, decodeTokensPerSecond: 68,
            availableMemoryBytes: soloAvailable, workspaceBytes: workspace)
        let soloMax = geometry.soloMaxContextTokens(device: soloDevice)
        #expect((199_000...201_000).contains(soloMax))

        let pairDevices = [
            StageDeviceProfile(name: "rank0", prefillTokensPerSecond: 8300, decodeTokensPerSecond: 68,
                               availableMemoryBytes: soloAvailable, workspaceBytes: workspace),
            StageDeviceProfile(name: "rank1", prefillTokensPerSecond: 8300, decodeTokensPerSecond: 68,
                               availableMemoryBytes: soloAvailable, workspaceBytes: workspace),
        ]
        let cut = try #require(geometry.balancedCut(contextTokens: 200_000))
        let pairCaps = try #require(geometry.pairMaxContextTokens(devices: pairDevices, cut: cut))
        let pairMax = try #require(pairCaps.min())
        #expect(Double(pairMax) > Double(soloMax) * 1.8)
        let pairQuote = try geometry.quote(cut: cut, contextTokens: pairMax)
        #expect(pairQuote.ranks[0].totalBytes + workspace <= soloAvailable)
        #expect(pairQuote.ranks[1].totalBytes + workspace <= soloAvailable)
        let over = try geometry.quote(cut: cut, contextTokens: 1_500_000)
        #expect(over.ranks.contains { $0.totalBytes + workspace > soloAvailable })
    }

    @Test func maximumContextCapsAtDeclaredWindowWhenMemoryIsAmple() {
        let geometry = StageModelGeometry.gemma4_26B
        let device = StageDeviceProfile(name: "ample", prefillTokensPerSecond: 3000, decodeTokensPerSecond: 80,
                                        availableMemoryBytes: 512 << 30, workspaceBytes: 2 << 30)
        #expect(geometry.soloMaxContextTokens(device: device) == 262_144)
    }

    @Test func malformedGeometryArraysAndWindowsAreRefused() throws {
        let kinds: [StageLayerKind] = [.gatedDeltaNet, .sparseAttention]
        func make(kinds: [StageLayerKind] = kinds, hidden: Int = 8, context: Int = 16,
                  kv: [Int] = [0, 2392], windows: [Int?] = [nil, nil], fixed: [Int] = [1, 0],
                  weights: [Int] = [100, 100]) throws -> StageModelGeometry {
            try StageModelGeometry(
                family: .qwen4MoE35BA3B, hiddenSize: hidden, layerKinds: kinds, residualStreams: 1,
                activationBytes: 2, maximumContextTokens: context, vocabularySize: 8, mtpHeadLayers: 0,
                layerKVBytesPerToken: kv, layerKVWindow: windows, layerFixedStateBytes: fixed,
                layerWeightBytes: weights)
        }
        #expect(try make().layerCount == 2)
        #expect(throws: StageError.self) { _ = try make(kv: [0]) }
        #expect(throws: StageError.self) { _ = try make(windows: [nil]) }
        #expect(throws: StageError.self) { _ = try make(fixed: [1]) }
        #expect(throws: StageError.self) { _ = try make(weights: [100]) }
        #expect(throws: StageError.self) { _ = try make(kinds: []) }
        #expect(throws: StageError.self) { _ = try make(hidden: 0) }
        #expect(throws: StageError.self) { _ = try make(context: 0) }
        #expect(throws: StageError.self) { _ = try make(kv: [-1, 2392]) }
        #expect(throws: StageError.self) { _ = try make(windows: [0, nil]) }
        #expect(throws: StageError.self) { _ = try make(weights: [-1, 100]) }
    }
}
