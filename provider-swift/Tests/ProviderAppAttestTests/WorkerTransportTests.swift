import Darwin
import Foundation
import XCTest
@testable import ProviderAppAttest

final class WorkerTransportTests: XCTestCase {
    private func pipePair() throws -> (WorkerDescriptor, WorkerDescriptor) {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else { throw AppAttestWorkerError.systemFailure }
        let input = WorkerDescriptor(descriptors[0]), output = WorkerDescriptor(descriptors[1])
        try WorkerDescriptor.configure(input.fd); try WorkerDescriptor.configure(output.fd)
        return (input, output)
    }

    func testFrameRoundTripAndExactSizeBound() throws {
        let frame = WorkerFrame(generation: UUID(), sequence: 3, body: .authenticated)
        let encoded = try WorkerFraming.encode(frame)
        XCTAssertNoThrow(try WorkerFraming.encode(frame, limit: encoded.count - 4))
        XCTAssertThrowsError(try WorkerFraming.encode(frame, limit: encoded.count - 5)) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .frameTooLarge)
        }
        let (input, output) = try pipePair()
        try output.write(encoded, deadline: WorkerDeadline(seconds: 1))
        let decoded = try WorkerFraming.read(WorkerFrame.self, from: input, deadline: WorkerDeadline(seconds: 1))
        XCTAssertEqual(decoded.generation, frame.generation)
        XCTAssertEqual(decoded.sequence, 3)
        guard case .authenticated = decoded.body else { return XCTFail("wrong message body") }
    }

    func testOversizedAndEmptyLengthFailWithoutReadingBody() throws {
        let headers: [[UInt8]] = [[0, 0, 0, 0], [0, 1, 0, 1], [255, 255, 255, 255]]
        for header in headers {
            let (input, output) = try pipePair()
            try output.write(Data(header), deadline: WorkerDeadline(seconds: 1))
            XCTAssertThrowsError(try WorkerFraming.read(WorkerFrame.self, from: input, deadline: WorkerDeadline(seconds: 1))) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .frameTooLarge)
            }
        }
    }

    func testFragmentedHeaderCannotRenewAbsoluteDeadline() throws {
        let (input, output) = try pipePair()
        try output.write(Data([0, 0]), deadline: WorkerDeadline(seconds: 1))
        let deadline = WorkerDeadline(seconds: 0.03)
        let started = ContinuousClock.now
        XCTAssertThrowsError(try WorkerFraming.read(WorkerFrame.self, from: input, deadline: deadline)) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .deadlineExceeded)
        }
        XCTAssertLessThan((ContinuousClock.now - started).components.seconds, 1)
        XCTAssertEqual(deadline.remaining, 0)
    }

    func testTruncatedBodyAndUnknownSigningRPCRejected() throws {
        let (input, output) = try pipePair()
        try output.write(Data([0, 0, 0, 10, 123]), deadline: WorkerDeadline(seconds: 1))
        XCTAssertThrowsError(try WorkerFraming.read(WorkerFrame.self, from: input, deadline: WorkerDeadline(seconds: 0.03))) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .deadlineExceeded)
        }
        let arbitrarySign = #"{"generation":"00000000-0000-0000-0000-000000000001","sequence":1,"body":{"sign":{"hash":"anything"}}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(WorkerFrame.self, from: Data(arbitrarySign.utf8)))
    }

    func testGenerationAndSequenceFenceReplays() throws {
        let generation = UUID()
        var order = WorkerExchangeOrder(generation: generation)
        let old = WorkerFrame(generation: generation, sequence: 0, body: .authenticated)
        try order.require(old)
        XCTAssertEqual(try order.next(), 1)
        XCTAssertThrowsError(try order.require(old))
        XCTAssertThrowsError(try order.require(WorkerFrame(generation: UUID(), sequence: 1, body: .authenticated)))
        XCTAssertThrowsError(try order.require(WorkerFrame(generation: generation, sequence: 2, body: .authenticated)))
        XCTAssertNoThrow(try order.require(WorkerFrame(generation: generation, sequence: 1, body: .authenticated)))
    }

    func testQualificationObservationsAreOrderedBoundedAndGenerationFenced() throws {
        var phases = WorkerAssertionEventOrder()
        XCTAssertThrowsError(try phases.accept(.callbackDiscarded))
        try phases.accept(.submitted)
        XCTAssertThrowsError(try phases.accept(.submitted))
        try phases.accept(.callbackDiscarded)
        XCTAssertThrowsError(try phases.accept(.callbackDiscarded))
        let generation = UUID()
        var exchange = WorkerExchangeOrder(generation: generation)
        _ = try exchange.next()
        XCTAssertNoThrow(try exchange.require(WorkerFrame(generation: generation, sequence: 1, body: .assertionQualificationEvent(.submitted))))
        XCTAssertThrowsError(try exchange.require(WorkerFrame(generation: UUID(), sequence: 1, body: .assertionQualificationEvent(.submitted))))
        XCTAssertThrowsError(try exchange.require(WorkerFrame(generation: generation, sequence: 0, body: .assertionQualificationEvent(.callbackDiscarded))))
    }

    /// The bootstrap pipe carries only what lets the parent recognise `hello`.
    /// The values the worker acts on come in `bind`, from an authenticated sender.
    func testBootstrapCarriesNoTrustedValueAndBindNoPrivateKey() throws {
        let bootstrap = WorkerBootstrap(version: WorkerBootstrap.version, generation: UUID(), secret: Data(repeating: 4, count: 32))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(bootstrap)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["version", "generation", "secret"])
        XCTAssertEqual(object["version"] as? Int, 2)
        let binding = WorkerBinding(scope: "https://coordinator.invalid", endpointPublicKey: Data(repeating: 3, count: 32).base64EncodedString(),
                                    qualificationFaultsAllowed: true)
        let bound = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(binding)) as? [String: Any])
        XCTAssertEqual(Set(bound.keys), ["scope", "endpointPublicKey", "qualificationFaultsAllowed"])
        XCTAssertTrue(binding.isValid)
        // `secret` is the independent launch nonce, not endpoint key material.
        XCTAssertNotEqual(bootstrap.secret.base64EncodedString(), binding.endpointPublicKey)
        for invalid in [WorkerBinding(scope: "", endpointPublicKey: binding.endpointPublicKey, qualificationFaultsAllowed: false),
                        WorkerBinding(scope: String(repeating: "s", count: 2049), endpointPublicKey: binding.endpointPublicKey, qualificationFaultsAllowed: false),
                        WorkerBinding(scope: binding.scope, endpointPublicKey: "not-a-key", qualificationFaultsAllowed: false)] {
            XCTAssertFalse(invalid.isValid)
        }
    }

    func testQualificationRequiresExactExplicitOptIn() {
        for value in ["", "true", "0", "yes"] {
            XCTAssertFalse(AppAttestWorkerSelection.enabled(in: [AppAttestWorkerSelection.qualificationEnvironment: value]))
        }
        XCTAssertFalse(AppAttestWorkerSelection.enabled(in: [:]))
        XCTAssertTrue(AppAttestWorkerSelection.enabled(in: [AppAttestWorkerSelection.qualificationEnvironment: "1"]))
    }

    func testTypedExchangeRejectsMalformedContext() throws {
        var request = AppAttestShadowPayload(action: "prepare", session: Data(repeating: 1, count: 32).base64EncodedString())
        request.protocolVersion = 3; request.environment = "production"; request.accountScope = String(repeating: "a", count: 64)
        let status = AppAttestStatus(osVersion: "27.0.1", osBuild: "test", appVersion: "test", chip: "test", binaryHash: String(repeating: "a", count: 64))
        XCTAssertNoThrow(try WorkerRequestValidation.validate(request, status: status))
        request.action = "sign"
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
        request.action = "prepare"; request.accountScope = String(repeating: "X", count: 64)
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
        request.accountScope = String(repeating: "a", count: 64); request.proof = "caller-selected-proof"
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
    }

    func testWorkerRequestValidationRejectsResponseOnlyFields() throws {
        var request = AppAttestShadowPayload(action: "prepare", session: Data(repeating: 1, count: 32).base64EncodedString())
        request.protocolVersion = 3; request.environment = "production"; request.accountScope = String(repeating: "a", count: 64)
        let status = AppAttestStatus(osVersion: "27.0.1", osBuild: "test", appVersion: "test", chip: "test", binaryHash: String(repeating: "a", count: 64))
        XCTAssertNoThrow(try WorkerRequestValidation.validate(request, status: status))
        request.availabilityReason = .optInMissing
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
        request.availabilityReason = nil
        request.sipEnabled = true
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
        request.sipEnabled = nil
        request.nativeErrorChain = [AppAttestNativeErrorEntry(domain: .devicecheck, code: 1)]
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
    }

    func testWorkerCiphertextMustBeCanonicalBase64() throws {
        let canonical = Data(repeating: 0, count: 64).base64EncodedString()
        let noncanonical = String(canonical.dropLast(3)) + "B=="
        XCTAssertEqual(noncanonical.utf8.count, canonical.utf8.count)
        XCTAssertEqual(Data(base64Encoded: noncanonical)?.count, 64)
        XCTAssertNotEqual(noncanonical, canonical)
        XCTAssertTrue(WorkerRequestValidation.canonicalCiphertext(canonical))
        XCTAssertFalse(WorkerRequestValidation.canonicalCiphertext(noncanonical))
        XCTAssertFalse(WorkerRequestValidation.canonicalCiphertext(Data(repeating: 0, count: 39).base64EncodedString()))
        XCTAssertFalse(WorkerRequestValidation.canonicalCiphertext(Data(repeating: 0, count: 513).base64EncodedString()))

        var request = AppAttestShadowPayload(action: "assert", session: Data(repeating: 1, count: 32).base64EncodedString())
        request.protocolVersion = 3; request.environment = "production"; request.accountScope = String(repeating: "a", count: 64)
        request.keyID = Data(repeating: 2, count: 32).base64EncodedString()
        request.challenge = Data(repeating: 3, count: 32).base64EncodedString()
        let status = AppAttestStatus(osVersion: "27.0.1", osBuild: "test", appVersion: "test", chip: "test", binaryHash: String(repeating: "a", count: 64))
        request.encryptedChallenge = ShadowEncryptedChallenge(ephemeralPublicKey: Data(repeating: 4, count: 32).base64EncodedString(), ciphertext: canonical)
        XCTAssertNoThrow(try WorkerRequestValidation.validate(request, status: status))
        request.encryptedChallenge?.ciphertext = noncanonical
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
    }

    func testCustodyAnswerRequiresExactCanonicalNonce() {
        let generation = UUID()
        let prefix = "darkbloom.app-attest.worker-custody.v1:\(generation.uuidString):"
        let canonical = Data(repeating: 7, count: 32).base64EncodedString()
        let noncanonical = String(canonical.dropLast(2)) + "B="
        XCTAssertTrue(WorkerRequestValidation.canonicalCustodyAnswer(prefix + canonical, generation: generation))
        XCTAssertFalse(WorkerRequestValidation.canonicalCustodyAnswer(prefix + noncanonical, generation: generation))
        XCTAssertFalse(WorkerRequestValidation.canonicalCustodyAnswer(prefix, generation: generation))
        XCTAssertFalse(WorkerRequestValidation.canonicalCustodyAnswer(prefix + canonical + "A", generation: generation))
        XCTAssertFalse(WorkerRequestValidation.canonicalCustodyAnswer(prefix + canonical, generation: UUID()))
    }

    func testWorkerCodeIdentityRejectsDebuggingAndExecutableMemoryEntitlements() {
        let disallowed = ["get-task-allow", "com.apple.security.get-task-allow",
                          "com.apple.security.cs.disable-library-validation",
                          "com.apple.security.cs.allow-dyld-environment-variables",
                          "com.apple.security.cs.allow-unsigned-executable-memory",
                          "com.apple.security.cs.allow-jit",
                          "com.apple.security.cs.disable-executable-page-protection",
                          "com.apple.security.cs.debugger"]
        XCTAssertTrue(WorkerCodeIdentity.allowsHardenedServingEntitlements([:]))
        for key in disallowed {
            XCTAssertFalse(WorkerCodeIdentity.allowsHardenedServingEntitlements([key: NSNumber(value: true)]), key)
            XCTAssertTrue(WorkerCodeIdentity.allowsHardenedServingEntitlements([key: NSNumber(value: false)]), key)
        }
        XCTAssertTrue(WorkerCodeIdentity.allowsHardenedServingEntitlements(["com.apple.developer.devicecheck.app-attest-opt-in": "CDhash"]))
    }

    /// The worker serves the transcript versions the provider signs, 3 and 4,
    /// and bounds the serving members as it bounds the other status values.
    func testTypedExchangeAcceptsOnlySignedTranscriptVersions() throws {
        var request = AppAttestShadowPayload(action: "prepare", session: Data(repeating: 1, count: 32).base64EncodedString())
        request.environment = "production"; request.accountScope = String(repeating: "a", count: 64)
        var status = AppAttestStatus(osVersion: "27.0.1", osBuild: "test", appVersion: "test", chip: "test", binaryHash: String(repeating: "a", count: 64),
                                     servingMode: AppAttestServingMode.serve, coordinatorPeer: "coordinator.example")
        for version in [3, 4] {
            request.protocolVersion = version
            XCTAssertNoThrow(try WorkerRequestValidation.validate(request, status: status), "version \(version)")
        }
        for version in [nil, 2, 5] as [Int?] {
            request.protocolVersion = version
            XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status), "version \(String(describing: version))")
        }
        request.protocolVersion = 4
        status.coordinatorPeer = String(repeating: "h", count: 257)
        XCTAssertThrowsError(try WorkerRequestValidation.validate(request, status: status))
    }
}
