import Foundation
import Testing
@testable import ProviderCore

struct SovereignEnvelopeTests {
    @Test func nonceAndExactBodyAreRequired() throws {
        let bytes = Data("{}".utf8)
        let digest = try SignedSovereignPostureEnvelope.clientDataHash(postureBytes: bytes, coordinatorNonce: "n")
        #expect(digest.map { String(format: "%02x", $0) }.joined() == "2e9a7fd6bbbcb96d2b958e49cd51cc89dfab7cb96e06bc5a96fc266ab4b6034c")
        #expect(throws: (any Error).self) {
            try SignedSovereignPostureEnvelope.clientDataHash(postureBytes: bytes, coordinatorNonce: nil)
        }
    }
}
