import Foundation
import Testing
import DarkbloomClusterStageServing

@Suite("Public stage serving API")
struct StagePublicAPITests {
    @Test func publicHeaderAndGeometryInitializersCompileAndRoundTrip() throws {
        let stream = UUID()
        let payload = Data([1, 2, 3, 4])
        let header = StageHandoffHeader(
            kind: .activation, epoch: 1, boundary: 1, streamID: stream, sequence: 0,
            offset: 0, totalBytes: 4, payloadBytes: 4)
        let frame = try StageHandoffCodec.encode(header: header, payload: payload)
        let decoded = try StageHandoffCodec.decode(frame)
        #expect(decoded.payload == payload)
        #expect(decoded.header.streamID == stream)

        let geometry = try StageModelGeometry(
            family: .gemma4_26B, hiddenSize: 2816, layerKinds: [.fullAttention], residualStreams: 1,
            activationBytes: 2, maximumContextTokens: 16, vocabularySize: 8, mtpHeadLayers: 0,
            layerKVBytesPerToken: [4096], layerKVWindow: [nil], layerFixedStateBytes: [0],
            layerWeightBytes: [100])
        #expect(geometry.layerCount == 1)
        #expect(geometry.boundaryBytesPerToken == 5632)
    }
}
