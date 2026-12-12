import Foundation
import Testing
@testable import ProviderCore

@Suite("Provider sleep privacy", .serialized)
struct SleepPrivacyTests {
    @Test func hibernationPostureFailsClosed() {
        #expect(HibernateModePosture.parse(pmsetOutput: "System-wide:\n hibernatemode 0") == .safeMemoryOnly)
        #expect(HibernateModePosture.parse(pmsetOutput: " hibernatemode 25") == .hibernationImageEnabled(mode: 25))
        #expect(HibernateModePosture.parse(pmsetOutput: " hibernatemode 3").writesRAMToDiskOnSleep)
        #expect(HibernateModePosture.parse(pmsetOutput: " hibernatemode -1") == .unknown)
        #expect(HibernateModePosture.current(runner: { throw CocoaError(.fileReadUnknown) }).writesRAMToDiskOnSleep)
    }

    @Test func wipingOneCopyRevokesEveryCopyOfTheEndpointKey() throws {
        let key = NodeKeyPair.generate()
        let copy = key
        let peer = NodeKeyPair.generate()
        let secret = Data("private".utf8)
        let ciphertext = try peer.encrypt(recipientPublicKey: key.publicKeyBytes, plaintext: secret)
        #expect(try copy.decrypt(senderPublicKey: peer.publicKeyBytes, ciphertext: ciphertext) == secret)
        key.wipe()
        copy.wipe()
        #expect(copy.isWiped)
        #expect(!copy.isMemoryLocked)
        do {
            _ = try copy.decrypt(senderPublicKey: peer.publicKeyBytes, ciphertext: ciphertext)
            Issue.record("A wiped key decrypted a valid message")
        } catch CryptoError.keyWiped {}
        do {
            _ = try copy.precomputeSharedKey(recipientPublicKey: peer.publicKeyBytes)
            Issue.record("A wiped key computed a shared secret")
        } catch CryptoError.keyWiped {}
    }

    @Test func sleepAcknowledgmentStaysBoundedWhenReleasedBufferWipeQueueStalls() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        await loop.setSleepTeardownHooksForTesting(clearCache: {})

        let wipedBytes = SleepTestCounter()
        ReleasedBufferWipe.observeForTesting { wipedBytes.add($0) }
        defer { ReleasedBufferWipe.observeForTesting(nil) }

        var suspended = true
        ReleasedBufferWipe.suspendForTesting()
        defer {
            if suspended { ReleasedBufferWipe.resumeForTesting() }
        }

        // Enqueue a real decrypted zeroing buffer while the serial wipe queue is stalled.
        let payload = Data("sleep-secret-payload-over-14-bytes".utf8)
        let peer = NodeKeyPair.generate()
        let keyPair = await loop.keyPair
        let ciphertext = try peer.encrypt(recipientPublicKey: keyPair.publicKeyBytes, plaintext: payload)
        do {
            let decrypted = try keyPair.decrypt(senderPublicKey: peer.publicKeyBytes, ciphertext: ciphertext)
            #expect(decrypted == payload)
        }

        let started = ContinuousClock.now
        let outcome = await Task.detached {
            loop.handleSystemWillSleep(timeout: .milliseconds(80))
        }.value
        let elapsed = ContinuousClock.now - started

        let mid = loop.sleepPrivacySnapshotForTesting()
        #expect(outcome == .timedOut)
        #expect(elapsed < .seconds(1))
        #expect(mid.keyWiped)
        #expect(mid.localAdmissionClosed)
        #expect(mid.sleepInitiated)
        #expect(!mid.sleepCompleted)
        #expect(await loop.isDraining)
        #expect(wipedBytes.value == 0)

        // Resuming the queue allows the retained teardown task to finish and wipe pending buffers.
        ReleasedBufferWipe.resumeForTesting()
        suspended = false
        await loop.waitForSleepTeardownCompletionForTesting()

        let done = loop.sleepPrivacySnapshotForTesting()
        #expect(done.sleepCompleted)
        #expect(wipedBytes.value >= payload.count)
        // Repeated sleep callbacks after completion return immediately and idempotently.
        #expect(loop.handleSystemWillSleep(timeout: .milliseconds(50)) == .completed)
    }

    @Test func sleepAcknowledgmentStaysBoundedWhenCoordinatorShutdownStallsAndCompletesLater() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)

        let shutdownStarted = AsyncStream<Void>.makeStream()
        let releaseShutdown = AsyncStream<Void>.makeStream()
        let clearCacheCount = SleepTestCounter()
        let shutdownCount = SleepTestCounter()
        defer {
            shutdownStarted.continuation.finish()
            releaseShutdown.continuation.finish()
        }

        await loop.setSleepTeardownHooksForTesting(
            coordinatorShutdown: {
                shutdownCount.add(1)
                shutdownStarted.continuation.yield(())
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    Task.detached {
                        for await _ in releaseShutdown.stream { break }
                        continuation.resume()
                    }
                }
            },
            clearCache: { clearCacheCount.add(1) }
        )

        let started = ContinuousClock.now
        let outcome = await Task.detached {
            loop.handleSystemWillSleep(timeout: .milliseconds(80))
        }.value
        let elapsed = ContinuousClock.now - started

        var shutdownIterator = shutdownStarted.stream.makeAsyncIterator()
        try #require(await shutdownIterator.next() != nil)

        let mid = loop.sleepPrivacySnapshotForTesting()
        #expect(outcome == .timedOut)
        #expect(elapsed < .seconds(1))
        #expect(mid.keyWiped)
        #expect(mid.localAdmissionClosed)
        #expect(mid.sleepInitiated)
        #expect(!mid.sleepCompleted)
        #expect(await loop.isDraining)
        #expect(await loop.isShuttingDown)
        #expect(clearCacheCount.value == 0)

        // A second overlapping sleep notification joins the same retained teardown task.
        let secondOutcome = await Task.detached {
            loop.handleSystemWillSleep(timeout: .milliseconds(40))
        }.value
        #expect(secondOutcome == .timedOut)
        #expect(shutdownCount.value == 1)

        // Unblocking coordinator shutdown lets the single retained teardown task finish cleanly.
        releaseShutdown.continuation.yield(())
        await loop.waitForSleepTeardownCompletionForTesting()

        let done = loop.sleepPrivacySnapshotForTesting()
        #expect(done.sleepCompleted)
        #expect(clearCacheCount.value == 1)
        #expect(shutdownCount.value == 1)
        #expect(loop.handleSystemWillSleep(timeout: .milliseconds(50)) == .completed)
    }
}

private final class SleepTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    var value: Int { lock.withLock { storage } }
    func add(_ delta: Int) { lock.withLock { storage += delta } }
}
