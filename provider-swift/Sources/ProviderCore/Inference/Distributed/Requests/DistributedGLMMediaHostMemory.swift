import Foundation
import DarkbloomClusterProtocol
import MLXLMServer
import MLXVLM

/// The leader's host memory for one GLM pair request's media, charged on the
/// shared host ledger (`DistributedMediaHostBudget`) before anything is
/// decoded. It is the single-Mac product's preparation price without the
/// vision tower, which runs on rank 0 under that rank's own quote: each image
/// priced from its header and each video from its container
/// (`GLM5NextVisionBudget.hostPreparation`), or, when a part can't be read that
/// way or geometry pricing is off, the header-priced decode plus the
/// processor's ceilings. Beside it, the working allowance, the encoded bytes
/// the ingress copies out of the request, and the envelope that carries them
/// to rank 0, twice (its base64 text, no longer than the data URIs it came
/// from, and its JSON), with a mebibyte of metadata.
enum DistributedGLMMediaHostMemory {
    private typealias Budget = GLM5NextVisionBudget

    static func bytes(
        request: OpenAIChatCompletionRequest, processor: GLM5NextProcessorConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> UInt64 {
        let encoded = encodedBound(request)
        let preparation: UInt64
        if Budget.pricesGeometry(environment: environment), let shapes = await GLM5NextMediaShapes.probe(request),
           let priced = Budget.hostPreparation(shapes: shapes, processor: processor) {
            preparation = priced.bytes
        } else {
            // As `hostPreparation`, the decode's own encoded bytes too.
            preparation = Budget.saturating([
                MediaIngest.projectedDecodeBytes(request),
                MediaIngest.hasVideo(request) ? UInt64(processor.maximumDecodedBytes) : 0,
                Budget.saturating(UInt64(processor.maximumPreparedBytes), times: 3),
                encoded,
            ])
        }
        let envelope = Budget.saturating([encoded, 1 << 20])
        return Budget.saturating([
            preparation, Budget.fixedWorkingBytes, encoded, Budget.saturating(envelope, times: 2),
        ])
    }

    /// At least the bytes every image and video part decodes to: its data
    /// URI's length (base64 carries 3 bytes in 4 characters).
    static func encodedBound(_ request: OpenAIChatCompletionRequest) -> UInt64 {
        var total: UInt64 = 0
        for message in request.messages {
            guard case .parts(let parts) = message.content else { continue }
            for part in parts {
                switch part {
                case .imageURL(let uri), .videoURL(let uri):
                    total = Budget.saturating([total, UInt64(uri.utf8.count)])
                default: continue
                }
            }
        }
        return total
    }
}
