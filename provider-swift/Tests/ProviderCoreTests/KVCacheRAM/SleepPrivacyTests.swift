import Foundation
import Testing
@testable import ProviderCore

@Suite("Provider sleep privacy")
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
}
