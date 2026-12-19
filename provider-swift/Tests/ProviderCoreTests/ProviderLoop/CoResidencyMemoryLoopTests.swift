import Foundation
import Testing

@testable import ProviderCore

/// Wiring of the default-off co-residency planner into evictUntilAvailable.
/// The suite is serialized because it sets the process environment switch.
@Suite("Co-residency memory loop wiring", .serialized)
struct CoResidencyMemoryLoopTests {
    private static let gib = 1 << 30

    private static func withSwitch(_ value: String?, _ body: () async throws -> Void) async rethrows {
        let key = CoResidencyMemoryPolicy.environmentKey
        let previous = ProcessInfo.processInfo.environment[key]
        if let value { setenv(key, value, 1) } else { unsetenv(key) }
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        try await body()
    }

    @Test("both co-residency switches are forwarded to the provider LaunchAgent")
    func switchesForwarded() {
        let key = CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [CoResidencyMemoryPolicy.environmentKey: "1"])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(
            CoResidencyMemoryPolicy.environmentKey))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(
            CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(
            CoResidencyMemoryPolicy.environmentKey))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(
            CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey))
    }

    @Test("switch on refuses a ping-pong load without unloading the incumbent")
    func switchOnRefusesThrash() async throws {
        try await Self.withSwitch("1") {
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
            await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1)
            let stub = makeInertStubBridge(modelId: "incumbent", kvBytesCapacity: Self.gib)
            await loop.modelLoadingInstallSlot(
                "incumbent", bridge: stub.bridge, weightsBytes: 120 * Self.gib)
            await loop.noteResidencyUnload(
                "returning", cause: .memory, at: Date().addingTimeInterval(-12))

            do {
                try await loop.evictUntilAvailable(
                    weightsGb: 100, targetModelId: "returning")
                Issue.record("expected the anti-thrash refusal")
            } catch let InferenceError.modelLoadFailed(message) {
                #expect(message.hasPrefix("Insufficient memory"))
                #expect(message.contains("anti-thrash window"))
                #expect(message.contains("refusing without evicting"))
            }

            #expect(await loop.modelLoadingResidentIDs() == ["incumbent"])
            #expect(stub.engine.shutdownCalls == 0)
        }
    }

    @Test("switch on still evicts an LRU victim when the target was not recently evicted")
    func switchOnEvictsWhenNoThrash() async throws {
        try await Self.withSwitch("1") {
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
            await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1)
            let stub = makeInertStubBridge(modelId: "idle-resident", kvBytesCapacity: Self.gib)
            await loop.modelLoadingInstallSlot(
                "idle-resident", bridge: stub.bridge, weightsBytes: 120 * Self.gib)

            do {
                try await loop.evictUntilAvailable(
                    weightsGb: 100, targetModelId: "fresh-arrival")
                Issue.record("expected the insufficient-memory refusal after the eviction")
            } catch let InferenceError.modelLoadFailed(message) {
                #expect(message.hasPrefix("Insufficient memory"))
                #expect(!message.contains("anti-thrash"))
            }

            #expect(await loop.modelLoadingResidentIDs().isEmpty)
            #expect(stub.engine.shutdownCalls == 1)
        }
    }

    @Test("switch off keeps the parent LRU eviction even after a recent unload")
    func switchOffParentParity() async throws {
        try await Self.withSwitch(nil) {
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
            await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1)
            let stub = makeInertStubBridge(modelId: "incumbent", kvBytesCapacity: Self.gib)
            await loop.modelLoadingInstallSlot(
                "incumbent", bridge: stub.bridge, weightsBytes: 120 * Self.gib)
            await loop.noteResidencyUnload(
                "returning", cause: .memory, at: Date().addingTimeInterval(-12))

            do {
                try await loop.evictUntilAvailable(
                    weightsGb: 100, targetModelId: "returning")
                Issue.record("expected the parent refusal after eviction")
            } catch let InferenceError.modelLoadFailed(message) {
                #expect(message.hasPrefix("Insufficient memory"))
                #expect(!message.contains("anti-thrash"))
            }

            #expect(await loop.modelLoadingResidentIDs().isEmpty)
            #expect(stub.engine.shutdownCalls == 1)
        }
    }

    @Test("switch on ignores a non-memory unload for the anti-thrash window")
    func switchOnIgnoresIdleTimeoutUnload() async throws {
        try await Self.withSwitch("1") {
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
            await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1)
            let stub = makeInertStubBridge(modelId: "idle-resident", kvBytesCapacity: Self.gib)
            await loop.modelLoadingInstallSlot(
                "idle-resident", bridge: stub.bridge, weightsBytes: 120 * Self.gib)
            await loop.noteResidencyUnload(
                "returning", cause: .idleTimeout, at: Date().addingTimeInterval(-12))

            do {
                try await loop.evictUntilAvailable(
                    weightsGb: 100, targetModelId: "returning")
                Issue.record("expected the insufficient-memory refusal after the eviction")
            } catch let InferenceError.modelLoadFailed(message) {
                #expect(message.hasPrefix("Insufficient memory"))
                #expect(!message.contains("anti-thrash"))
            }

            #expect(await loop.modelLoadingResidentIDs().isEmpty)
            #expect(stub.engine.shutdownCalls == 1)
        }
    }

    @Test("switch on shrinks survivor KV slack toward its floor before evicting")
    func switchOnShrinksKVBeforeEvicting() async throws {
        try await Self.withSwitch("1") {
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
            await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1)
            // 8 GiB grant, floor 1 GiB: 7 GiB of elastic slack.
            let stub = makeInertStubBridge(
                modelId: "elastic-resident", kvBytesCapacity: 8 * Self.gib)
            await loop.modelLoadingInstallSlot(
                "elastic-resident", bridge: stub.bridge, weightsBytes: 120 * Self.gib)

            do {
                try await loop.evictUntilAvailable(
                    weightsGb: 100, targetModelId: "fresh-arrival")
                Issue.record("expected the insufficient-memory refusal after eviction")
            } catch let InferenceError.modelLoadFailed(message) {
                #expect(message.hasPrefix("Insufficient memory"))
            }

            #expect(stub.engine.capacityUpdates.first == Self.gib)
            #expect(await loop.modelLoadingResidentIDs().isEmpty)
            #expect(stub.engine.shutdownCalls == 1)
        }
    }
}
