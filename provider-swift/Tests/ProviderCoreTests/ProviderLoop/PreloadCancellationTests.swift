import Foundation
import Testing
@testable import ProviderCore

@Suite("Coordinator preload cancellation", .serialized)
struct PreloadCancellationTests {
    @Test func cancelledPreloadAnswersFailedAndUntracksBeforeTheNextRequest() async throws {
        let fixture = try await AutopilotPlacementFixture.make(resident: [])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        let model = AutopilotPlacementFixture.ordinary
        let replies = AutopilotRecorder()

        await loop.modelLoadingMarkLoading(model)
        await loop.handleLoadModelRequest(modelId: model, send: SendHandle(replies.append))
        #expect(await modelLoadingWaitUntil { await loop.modelLoadingLoadingWaiterCount(model) == 1 })
        let first = try #require(await loop.preloadTasks[model])
        let firstId = try #require(await loop.preloadTaskIds[model])

        first.cancel()
        await loop.modelLoadingClearLoading(model)
        await loop.modelLoadingResumeLoadingWaiters(model)
        await first.value

        #expect(await !loop.preloadTasks.keys.contains(model))
        #expect(await !loop.preloadTaskIds.keys.contains(model))
        #expect(replies.legacyStatuses == [.started, .failed])
        #expect(replies.legacyErrors.last == ProviderLoop.preloadCancelledError)

        // A new request after the cancellation starts a fresh preload instead of
        // coalescing onto the finished task and leaving the coordinator waiting.
        await loop.modelLoadingMarkLoading(model)
        await loop.handleLoadModelRequest(modelId: model, send: SendHandle(replies.append))
        #expect(await modelLoadingWaitUntil { await loop.modelLoadingLoadingWaiterCount(model) == 1 })
        let second = try #require(await loop.preloadTasks[model])
        let secondId = try #require(await loop.preloadTaskIds[model])
        #expect(secondId != firstId)
        #expect(replies.legacyStatuses == [.started, .failed, .started])

        await loop.modelLoadingClearLoading(model)
        await loop.modelLoadingResumeLoadingWaiters(model)
        await second.value
        #expect(replies.legacyStatuses == [.started, .failed, .started, .failed])
    }
}
