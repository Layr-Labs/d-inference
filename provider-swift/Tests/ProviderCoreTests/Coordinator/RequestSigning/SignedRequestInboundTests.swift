import CryptoKit
import Foundation
import Testing

@testable import ProviderCore

/// An ordinary request's coordinator signature on the receive path: a refused
/// one never reaches the serving loop and releases its reservation; a repeat
/// gets no answer at all; a verified one reaches the loop with its signed values.
@Suite("Coordinator request signature on the receive path")
struct SignedRequestInboundTests {
    let provider = NodeKeyPair.generate()

    struct Served: Equatable {
        let id: String
        let cacheScope: String?
        let signedModel: String?
    }

    struct Outcome {
        var served: [Served] = []
        var released: [String] = []
        var skewCrossings = 0
    }

    private var required: CoordinatorRequestVerifier { .init(pins: [BlindRequestFixture.pin], requireSignature: true) }
    private var checking: CoordinatorRequestVerifier { .init(pins: [BlindRequestFixture.pin], requireSignature: false) }

    @Test func unsignedRequestIsRefusedWhenSignaturesAreRequired() async throws {
        let fixture = SignedRequestFixture()
        let outcome = try await feed([fixture.frame(recipient: provider.publicKeyBytes, signed: false)], to: required)
        #expect(outcome.served.isEmpty)
        #expect(outcome.released == [fixture.reservationID.map { $0.lowercased() } ?? ""])
    }

    @Test func unsignedRequestIsServedWhenSignaturesAreNotRequired() async throws {
        let fixture = SignedRequestFixture()
        let outcome = try await feed([fixture.frame(recipient: provider.publicKeyBytes, signed: false)], to: checking)
        #expect(outcome.served.map(\.id) == [fixture.requestID])
        #expect(outcome.served.first?.signedModel == nil)
        #expect(outcome.released.isEmpty)
    }

    /// A signature that is present must verify, required or not.
    @Test func requestSignedByAnotherKeyIsRefused() async throws {
        let fixture = SignedRequestFixture(signingKey: Curve25519.Signing.PrivateKey())
        let outcome = try await feed([fixture.frame(recipient: provider.publicKeyBytes)], to: checking)
        #expect(outcome.served.isEmpty)
        #expect(outcome.released == [fixture.reservationID.map { $0.lowercased() } ?? ""])
    }

    @Test func requestSignedForAnotherProviderIsRefused() async throws {
        let fixture = SignedRequestFixture()
        let frame = try fixture.frame(recipient: provider.publicKeyBytes,
                                      signedFor: NodeKeyPair.generate().publicKeyBytes)
        let outcome = try await feed([frame], to: checking)
        #expect(outcome.served.isEmpty)
        #expect(outcome.released == [fixture.reservationID.map { $0.lowercased() } ?? ""])
    }

    /// The coordinator's signature is served once. A second copy, or the
    /// same request id signed again, gets no answer, so the copy being served
    /// keeps its reservation.
    @Test func signedRequestIsServedOnce() async throws {
        let fixture = SignedRequestFixture()
        let first = try fixture.frame(recipient: provider.publicKeyBytes)
        let resigned = try fixture.frame(recipient: provider.publicKeyBytes)
        let outcome = try await feed([first, first, resigned], to: required)
        #expect(outcome.served.map(\.id) == [fixture.requestID])
        #expect(outcome.released.isEmpty)
    }

    /// The loop sees the signed `cache_scope` and `model`, not the frame's
    /// clear copy.
    @Test func verifiedRequestCarriesItsSignedValues() async throws {
        let fixture = SignedRequestFixture(model: "signed-model", cacheScope: "signed-scope")
        let frame = try fixture.frame(recipient: provider.publicKeyBytes, clearCacheScope: "clear-scope")
        let outcome = try await feed([frame], to: checking)
        #expect(outcome.served == [Served(id: fixture.requestID, cacheScope: "signed-scope", signedModel: "signed-model")])
    }

    /// Without a pin the provider serves as before, signed or not, which is
    /// what every build ships with today.
    @Test func withoutAPinEveryRequestIsServed() async throws {
        let signed = try SignedRequestFixture(signingKey: Curve25519.Signing.PrivateKey())
            .frame(recipient: provider.publicKeyBytes, clearCacheScope: "clear-scope")
        let unsigned = try SignedRequestFixture().frame(recipient: provider.publicKeyBytes, signed: false)
        for verifier in [CoordinatorRequestVerifier.none, nil] {
            let outcome = try await feed([signed, unsigned], to: verifier)
            #expect(outcome.served.map(\.id) == [signed.requestId, unsigned.requestId])
            #expect(outcome.served.first?.cacheScope == "clear-scope")
            #expect(outcome.released.isEmpty)
        }
    }

    /// A build that requires signatures asks to register again, once, when
    /// its measured skew crosses the coordinator's stop (270 s, inside the
    /// 300 s window, so these requests still verify); a build that only
    /// checks never does.
    @Test func skewCrossingAsksToRegisterAgainOnRequiringBuilds() async throws {
        let skewed = Int64(Date().timeIntervalSince1970 * 1000) - 280_000
        let frames = try (0..<2).map { _ in
            try SignedRequestFixture(issuedAtMs: skewed).frame(recipient: provider.publicKeyBytes)
        }
        let requiring = try await feed(frames, to: required)
        #expect(requiring.skewCrossings == 1)
        #expect(requiring.served.count == 2)
        #expect(requiring.released.isEmpty)
        #expect(try await feed(frames, to: checking).skewCrossings == 0)
    }

    /// Feeds `frames` to one client and returns what reached the serving
    /// loop, the reservations released, and the re-registrations asked.
    /// `nil` takes the client's default verifier, the one this build ships.
    private func feed(_ frames: [CoordinatorMessage.InferenceRequest],
                      to verifier: CoordinatorRequestVerifier?) async throws -> Outcome {
        let client = CoordinatorClient(config: .init(
            url: "",
            hardware: HardwareInfo(machineModel: "Mac16,5", chipName: "Apple M4 Max",
                chipFamily: .m4, chipTier: .max, memoryGb: 128, memoryAvailableGb: 124,
                cpuCores: .init(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40, memoryBandwidthGbs: 546),
            models: [], backendName: "mlx-swift", publicKey: provider.publicKeyBase64,
            requestVerifier: verifier),
            stats: AtomicProviderStats(), state: ProviderState(), liveAPNsToken: { nil })
        let (outbound, continuation) = AsyncStream<OutboundMessage>.makeStream()
        let router = await client.outboundRouter
        router.activate(continuation)
        // An empty URL fails before any network use; the first reconnect waits
        // out the test, and shutdown ends the event stream.
        let (events, _) = await client.start()
        for frame in frames {
            let wire = try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(frame))
            await client.handleIncomingFrame(wire, receivedAt: .now)
        }
        await client.shutdown()
        continuation.finish()
        var outcome = Outcome()
        for await message in outbound {
            if case .serviceReservationReleased(let id) = message { outcome.released.append(id) }
        }
        for await event in events {
            switch event {
            case .inferenceRequest(let id, _, _, _, let cacheScope, _, _, _, _, _, _, _, _, _, _, _, _, _, let signedModel):
                outcome.served.append(Served(id: id, cacheScope: cacheScope, signedModel: signedModel))
            case .requestSigningSkewCrossed:
                outcome.skewCrossings += 1
            default:
                break
            }
        }
        return outcome
    }
}
