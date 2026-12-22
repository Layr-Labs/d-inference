import Foundation
import Hummingbird
import MLXLLM
import ProviderBenchmark
import Testing
@testable import ProviderCore

@Suite(.serialized)
struct FlashNextLoadRefusalTests {
    static let id = "qwen3.8-flash-next"
    static let alias = ModelLoadingFixtures.model("fixture/alias", modelType: "qwen4_exp_text")
    static let flash = ModelLoadingFixtures.model(id, modelType: "qwen4_exp")
    static let gemma = ModelLoadingFixtures.model("gemma-4-26b-qat-4bit", modelType: "gemma4")
    static let a3b = ModelLoadingFixtures.model("qwen4-35b-a3b", modelType: "qwen4_moe")

    @Test func residentOfferRequiresUltraAndFittingQuote() async throws {
        #expect(!FlashNextLoadRefusal.supportsHost(tier: .max, memoryGb: 256))
        #expect(!FlashNextLoadRefusal.supportsHost(tier: nil, memoryGb: 512))
        #expect(!FlashNextLoadRefusal.supportsHost(tier: .ultra, memoryGb: 128))
        let resident = ModelLoadingFixtures.model(Self.id, memoryGb: 118.8, modelType: "qwen4_exp")
        let tooLarge = ModelLoadingFixtures.model("oversize", memoryGb: 170, modelType: "qwen4_exp_text")
        let ssd = ModelInfo(id: "ssd", modelType: "qwen4_exp", sizeBytes: 99 << 30,
            estimatedMemoryGb: 75.026, ssdOffloadedWeightBytes: 32_000_153_600)
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let path = try sandbox.makeSnapshot("flash", config: #"{"model_type":"qwen4_exp_text"}"#)
        try await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            try await FlashNextLoadRefusal.$simulatedUltra.withValue(.init(memoryGb: 192, offered: true)) {
                let models = [resident, tooLarge, ssd, Self.gemma, Self.a3b]
                let expected = Set([Self.id, Self.gemma.id, Self.a3b.id])
                #expect(!FlashNextLoadRefusal.blocks(resident))
                #expect(FlashNextLoadRefusal.blocks(tooLarge))
                #expect(FlashNextLoadRefusal.blocks(ssd))
                let server = StandaloneServer(models: models)
                #expect(Set(await server.advertisedModelIds()) == expected)
                let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox, models: models)
                #expect(Set(await loop.advertisedModels.keys) == expected)
                try Qwen4ExpPLEResidency.$requestedMode.withValue(.memory) {
                    try FlashNextLoadRefusal.checkBenchmark(Self.alias.id, directory: path)
                }
                Qwen4ExpPLEResidency.$requestedMode.withValue(.ssd) {
                    #expect(throws: FlashNextLoadRefusal.self) {
                        try FlashNextLoadRefusal.checkBenchmark(Self.alias.id, directory: path)
                    }
                }
            }
        }
    }

    @Test func theSwitchDecidesOnlyOnAnEligibleUltra() {
        #expect(FlashNextLoadRefusal.offers(nil) == FlashNextLoadRefusal.offeredByDefault)
        #expect(FlashNextLoadRefusal.offers("on") == FlashNextLoadRefusal.offeredByDefault)
        #expect(FlashNextLoadRefusal.offers("1") && !FlashNextLoadRefusal.offers("0"))
        let resident = ModelLoadingFixtures.model(Self.id, memoryGb: 118.8, modelType: "qwen4_exp")
        FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            for (memoryGb, offered) in [(UInt64(512), false), (128, true), (128, false)] {
                FlashNextLoadRefusal.$simulatedUltra.withValue(.init(memoryGb: memoryGb, offered: offered)) {
                    #expect(FlashNextLoadRefusal.blocks(resident), "\(memoryGb) GB, offered \(offered)")
                    #expect(throws: FlashNextLoadRefusal.self) { try FlashNextLoadRefusal.check(Self.id) }
                    #expect(FlashNextLoadRefusal.message.contains("unavailable") == !offered)
                }
            }
            FlashNextLoadRefusal.$simulatedUltra.withValue(.init(memoryGb: 192, offered: true)) {
                #expect(!FlashNextLoadRefusal.blocks(resident))
            }
        }
    }

    @Test func debugAndUnrelatedModels() throws {
        #expect(!FlashNextLoadRefusal.blocks(Self.id, type: "qwen4_exp"))
        try FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            #expect(FlashNextLoadRefusal.blocks("DarkBloom/Qwen3.8-Flash-Next-Q4-mtp"))
            #expect(FlashNextLoadRefusal.blocks(nil, type: " QWEN4_EXP_TEXT "))
            for model in [Self.a3b, Self.gemma] {
                try FlashNextLoadRefusal.check(model.id, type: model.modelType)
                try ModelRuntimeRequirements.requireLocalEligible(modelID: model.id, modelType: model.modelType, available: [])
                try ModelRuntimeRequirements.requireEligible(modelID: model.id, modelType: model.modelType, available: [])
            }
        }
    }

    @Test func standaloneStartupAndLiveInventory() async {
        await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            let server = StandaloneServer(models: [Self.flash, Self.alias, Self.gemma, Self.a3b])
            #expect(Set(await server.advertisedModelIds()) == Set([Self.gemma.id, Self.a3b.id]))
            #expect(await server.startupPreloadPlan(configuredModelIDs: [Self.id, Self.alias.id]).isEmpty)
            #expect(await server.setModels([Self.flash, Self.gemma]))
            #expect(await server.advertisedModelIds() == [Self.gemma.id])
            await #expect(throws: FlashNextLoadRefusal.self) { try await server.ensureModelLoaded(Self.id) }
            await #expect(throws: FlashNextLoadRefusal.self) { _ = try await server.acquireModel(Self.id) }
            #expect(await server.loadedModelIds().isEmpty)
        }
    }

    @Test func coordinatorPreloadRecoveryAndLocalAPI() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        try await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox, models: [Self.flash, Self.alias])
            #expect(await loop.startupPreloadPlan().isEmpty)
            await loop.enqueueSelectedModelRecovery([Self.id, Self.alias.id])
            #expect(await loop.selectedModelRecovery.isEmpty)
            #expect(await loop.advertisedModels.isEmpty)
            let replies = AutopilotRecorder()
            await loop.handleLoadModelRequest(modelId: Self.id, send: SendHandle(replies.append))
            #expect(replies.legacyErrors == [FlashNextLoadRefusal.code])
            #expect(await loop.preloadTasks.isEmpty)
            do {
                _ = try await loop.acquireModelForLocal(Self.id)
                Issue.record("Unexpected local load")
            } catch let refusal as FlashNextLoadRefusal {
                let (status, body) = try await ReasoningEffortLocalAPITests.localAnswer(refusal)
                #expect(status == .badRequest)
                #expect(body["code"] as? String == "model_load_refused_unsupported")
                #expect(body["message"] as? String == FlashNextLoadRefusal.message)
            }
        }
    }

    @Test func autopilotRejectsBeforeReservation() async throws {
        try await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            let loop = try await autopilotTestLoop(enabled: true, models: [Self.flash])
            let replies = AutopilotRecorder()
            let command = ModelAutopilotCommand(commandId: "flash", loadModelId: Self.id, unloadModelIds: [],
                expectedResidentModels: [], expiresAtMs: ProviderLoop.autopilotNowMs + 60_000, leaseSeconds: 0,
                sessionId: "session", revision: "test")
            await loop.handleModelAutopilot(command, send: SendHandle(replies.append))
            #expect(replies.statuses.map(\.status) == [.failed])
            #expect(replies.statuses.last?.error == FlashNextLoadRefusal.code)
            #expect(await loop.autopilotCommand == nil)
            #expect(await loop.autopilotInventoryModels[Self.id] == nil)
        }
    }

    @Test func directBenchmarkFactoriesRejectRenamedSnapshot() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let path = try sandbox.makeSnapshot("renamed", config: #"{"model_type":"qwen4_exp_text"}"#)
        let id = Self.alias.id
        let hardware = ModelLoadingFixtures.defaultHardware
        await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await ModelBenchmark.run(modelID: id, modelDirectory: path, hardware: hardware)
            }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await ThroughputSweep.run(modelID: id, modelDirectory: path, gemmaOptimizations: .init(), hardware: hardware)
            }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await ArrivalInvarianceBenchmark.run(modelID: id, modelDirectory: path, gemmaOptimizations: .init())
            }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await TeacherForcedBenchmark.run(modelID: id, modelDirectory: path, inputURL: path,
                    backend: "native", gemmaOptimizations: .init())
            }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await SchedulerPrefillBenchmark.run(modelID: id, modelDirectory: path,
                    promptLengths: [128], iterations: 1, gemmaOptimizations: .init())
            }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await SchedulerPrefillBenchmark.liveQwenPolicyEvaluation(modelID: id, modelDirectory: path,
                    expectedSnapshotAggregateSHA256: "unused", sourceSHA: nil)
            }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await BackendParityHarness.run(modelID: id, modelDirectory: path)
            }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await MTPProductionModelBundle.load(targetID: id, targetDirectory: path,
                    assistantID: "unused", assistantDirectory: path)
            }
        }
    }

    @Test func hotSwapAndFactoryRejectBeforeWeights() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let path = try sandbox.makeSnapshot("flash", config: #"{"model_type":"qwen4_exp"}"#)
        try await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            #expect(throws: FlashNextLoadRefusal.self) {
                _ = try ProviderModelSwitchValidation.scan([Self.id], capabilities: [],
                    resolveSnapshot: { _ in Issue.record("resolved snapshot"); return nil })
            }
            let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
            await #expect(throws: FlashNextLoadRefusal.self) { try await loop.validateModelSwitchSelfTests([Self.alias]) }
            #expect(throws: FlashNextLoadRefusal.self) { try FlashNextLoadRefusal.checkBenchmark(Self.alias.id, directory: path) }
            await #expect(throws: FlashNextLoadRefusal.self) {
                _ = try await ModelContainerLoading.loadContainer(from: path, modelID: Self.alias.id)
            }
        }
    }
}
