import AVFoundation
import MLXLMCommon
import MLXVLM
import Testing
@testable import ProviderCore

@Test func mimoMediaMemoryRefusalHasItsOwnBoundedReason() throws {
    let error = MiMoV26EncodedMediaIngress.outwardFailure(MiMoV26MultimodalError.reservationRejected)
    #expect(error as? MultiModelBatchSchedulerEngineError == .mediaMemoryUnavailable)
    let failure = ProviderLoop.sanitizedInferenceFailure(from: error, phase: .streamStart)
    #expect(failure.code == .capacity)
    #expect(failure.statusCode == 503)
    #expect(failure.errorReason == .mediaMemoryUnavailable)
    #expect(failure.terminalCause == nil)
    let wire = try ProviderProtocolCodec.encodeProviderMessage(.inferenceError(.init(requestId: "media-test", failure: failure)))
    #expect(String(decoding: wire, as: UTF8.self).contains("media_memory_unavailable"))
}

@Test func mimoVisionQuotaRefusalsDoNotBecomeEngineFaults() {
    let inputs: [any Error] = [
        MiMoV26VisionError.executionLimit("PRIVATE_DIMENSION"),
        MiMoV26Pixels.Failure.resourceLimit("PRIVATE_DIMENSION"),
    ]
    for input in inputs {
        let failure = ProviderLoop.sanitizedInferenceFailure(
            from: MiMoV26EncodedMediaIngress.outwardFailure(input), phase: .streamStart)
        #expect(failure.errorReason == .mediaMemoryUnavailable)
        #expect(failure.statusCode == 503)
        #expect(!failure.message.contains("PRIVATE_DIMENSION"))
    }
}

/// A size the native resize cannot use is the request's own, as is a clip whose
/// track does not load; the resize's overflow and settings failures stay faults.
@Test func mimoMediaDimensionsAreTheRequestsFault() {
    func wire(_ error: any Error) -> InferenceFailure {
        ProviderLoop.sanitizedInferenceFailure(
            from: MiMoV26EncodedMediaIngress.outwardFailure(error), phase: .streamStart)
    }
    let settings = try? MiMoV26MediaGeometry.Settings(
        patchSize: 16, mergeSize: 2, temporalPatchSize: 2, temporalCompressionRatio: 1,
        imageMinPixels: 4096, imageMaxPixels: 1 << 20, videoMinPixels: 4096,
        videoMaxPixels: 1 << 20, videoTotalMaxPixels: 1 << 22)
    for (height, width) in [(32, 6432), (6432, 32)] {
        do {
            _ = try MiMoV26MediaGeometry.image(
                height: height, width: width, settings: #require(settings))
            Issue.record("\(width) x \(height) was accepted")
        } catch {
            let failure = wire(error)
            #expect(failure.code == .invalidMedia && failure.statusCode == 400, "\(error)")
            #expect(failure.errorReason == .clientError)
        }
    }
    #expect(wire(MiMoV26MediaGeometry.Failure.unusableResize).statusCode == 400)
    #expect(wire(MiMoV26MediaGeometry.Failure.overflow("x")).statusCode == 500)
    #expect(wire(MiMoV26MediaGeometry.Failure.invalidSettings("x")).statusCode == 500)
    func native(_ code: AVError.Code) -> NSError {
        NSError(domain: AVFoundationErrorDomain, code: code.rawValue)
    }
    #expect(wire(native(.fileFailedToParse)).code == .invalidMedia)
    #expect(wire(native(.decoderTemporarilyUnavailable)).errorReason == .mediaMemoryUnavailable)
}

/// AVFoundation failing without a cause may pass on another provider.
@Test func mimoUnexplainedReaderErrorStaysRetryable() {
    let failure = ProviderLoop.sanitizedInferenceFailure(
        from: MiMoV26EncodedMediaIngress.outwardFailure(
            NSError(domain: AVFoundationErrorDomain, code: AVError.Code.unknown.rawValue)),
        phase: .streamStart)
    #expect(failure.statusCode == 503 && failure.errorReason == .mediaMemoryUnavailable)
}

/// Media with an output budget this Mac's cache can never hold is the capacity
/// refusal the text path gives, not an engine fault.
@Test func mimoMediaPastTheCacheIsACapacityRefusal() {
    let failure = ProviderLoop.sanitizedInferenceFailure(
        from: MiMoV26EncodedMediaIngress.outwardFailure(
            CBv2KVError.capacityExhausted(needed: 200_000, available: 1_000)),
        phase: .streamStart)
    #expect(failure.code == .capacity && failure.statusCode == 503)
}

@Test func mimoMediaMemoryRefusalDoesNotPublishAFalseTextBudgetVerdict() {
    let failure = InferenceFailure(code: .capacity, statusCode: 503, errorReason: .mediaMemoryUnavailable)
    let enriched = CapacityRejectionEnrichment.enrich(
        failure, modelId: "mimo-v2.6-flash-mopd", published: nil,
        fallbackReason: .tokenBudget, neededTokens: 131072)
    #expect(enriched == failure)
    #expect(CapacityRejectionReason(errorReason: .mediaMemoryUnavailable) == nil)
}

@Test func mimoMediaRefusalClassificationPreservesRealNativeFailures() {
    let error = MiMoV26EncodedMediaIngress.outwardFailure(MiMoV26MultimodalError.drainFailed)
    #expect(error as? MiMoV26MultimodalError == .drainFailed)
    let failure = ProviderLoop.sanitizedInferenceFailure(from: error, phase: .generation)
    #expect(failure.errorReason != .mediaMemoryUnavailable)
    #expect(failure.statusCode == 500)
}
