// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import MLXVLM
import Testing

@testable import ProviderCore

/// What a loaded model keeps beside its parameters (Inkling 2's packed attention tiles) is part of
/// its resident weight, so every budget that reads `weightsBytes` holds the room back.
@Suite("Bytes a model keeps beside its parameters")
struct ModelResidentExtrasTests {
    private class PlainModel: Module, LanguageModel, @unchecked Sendable {
        func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters)
            throws -> PrepareResult { .tokens(input.text) }
        func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
    }

    private final class PackedModel: PlainModel, ModelResidentExtras, @unchecked Sendable {
        let residentExtraBytes: Int
        init(_ bytes: Int) { residentExtraBytes = bytes }
    }

    private struct EmptyProcessor: UserInputProcessor {
        func prepare(input: UserInput) async throws -> LMInput { LMInput(tokens: MLXArray([1])) }
    }

    private func sizing(_ model: any LanguageModel, auxiliary: Int = 0) async -> SlotSizingSnapshot {
        await SlotSizingSnapshot.build(
            container: ModelContainer(
                context: ModelContext(
                    configuration: ModelConfiguration(id: "packed-model"), model: model,
                    processor: EmptyProcessor(), tokenizer: MuseGlimmerTestTokenizer())),
            modelPath: nil, fallbackDefaultMaxTokens: 64, auxiliaryWeightBytes: auxiliary)
    }

    /// Inkling 2 Mini's tiles, as the loaded model reported them on an M5 Ultra.
    static let tiles = 971_834_644

    @Test func packedTilesCountAsWeights() async {
        let plain = await sizing(PlainModel())
        let off = await sizing(PackedModel(0))
        let packed = await sizing(PackedModel(Self.tiles))
        #expect(off == plain)
        #expect(packed.targetWeightsBytes == plain.targetWeightsBytes + Self.tiles)
        #expect(packed.weightsBytes == plain.weightsBytes + Self.tiles)
        #expect(packed.fp16KVBytesPerToken == plain.fp16KVBytesPerToken)
    }

    /// The drafter's charge is replaced after its load; the tiles must survive that.
    @Test func replacingTheDraftersChargeKeepsTheTiles() async {
        let loaded = await sizing(PackedModel(Self.tiles), auxiliary: 3_000_000_000)
        #expect(loaded.weightsBytes == Self.tiles + 3_000_000_000)
        #expect(loaded.replacingAuxiliaryWeightBytes(0).weightsBytes == Self.tiles)
    }

    @Test func theFleetBudgetShrinksByTheTiles() async {
        func budget(_ sizing: SlotSizingSnapshot) -> UInt64 {
            UnifiedMemoryCap.kvBudgetBytes(
                physicalBytes: 96 << 30, residentWeightBytes: 25_000_000_000 + UInt64(sizing.weightsBytes),
                activationReserveBytes: 3 << 30)
        }
        let plain = await sizing(PlainModel())
        let packed = await sizing(PackedModel(Self.tiles))
        #expect(budget(plain) > budget(packed))
        #expect(budget(plain) - budget(packed) == UInt64(Self.tiles))
    }

    @Test func bothInklingModelsReportTheirTiles() {
        #expect(Inkling2Model.self is any ModelResidentExtras.Type)
        #expect(MLXVLM.Inkling2VLM.self is any ModelResidentExtras.Type)
    }
}
