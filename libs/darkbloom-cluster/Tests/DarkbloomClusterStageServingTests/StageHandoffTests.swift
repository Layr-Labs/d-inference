import Foundation
import Testing
@testable import DarkbloomClusterStageServing

@Suite("Segmented stage hand-off frames")
struct StageHandoffTests {
    private func payload(_ count: Int) -> Data {
        var data = Data(count: count)
        for index in 0..<count { data[index] = UInt8((index * 37 + 11) & 0xff) }
        return data
    }

    @Test(arguments: [1, 2, 3, 95, 96, 97, 4096, 16 * 1024])
    func frameRoundTripsExactBytesAndHeader(count: Int) throws {
        let stream = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let data = payload(count)
        let header = StageHandoffHeader(
            kind: .activation, epoch: 7, boundary: 20, streamID: stream, sequence: 3,
            offset: 100, totalBytes: UInt64(100 + count), payloadBytes: UInt32(count),
            digest: Data(repeating: 0, count: 32))
        let frame = try StageHandoffCodec.encode(header: header, payload: data)
        #expect(frame.count == StageHandoffHeader.byteCount + count)
        let decoded = try StageHandoffCodec.decode(frame)
        #expect(decoded.payload == data)
        #expect(decoded.header.kind == .activation)
        #expect(decoded.header.epoch == 7)
        #expect(decoded.header.boundary == 20)
        #expect(decoded.header.streamID == stream)
        #expect(decoded.header.sequence == 3)
        #expect(decoded.header.offset == 100)
        #expect(decoded.header.totalBytes == UInt64(100 + count))
        #expect(decoded.header.payloadBytes == UInt32(count))
        #expect(decoded.header.digest.count == 32)
    }

    @Test(arguments: [1, 7, 64, 1024])
    func segmentationAndReassemblyMatchEverySize(maxPayload: Int) throws {
        let stream = UUID()
        let data = payload(3000)
        var encoder = try StageHandoffEncoder(data: data, kind: .kvSnapshot, streamID: stream,
                                              epoch: 9, boundary: 17, maxPayloadBytes: maxPayload)
        var receiver = try StageHandoffReceiver(kind: .kvSnapshot, streamID: stream, epoch: 9,
                                                boundary: 17, maxPayloadBytes: maxPayload)
        var assembled = Data()
        var frames = 0
        while let frame = try encoder.nextFrame() {
            frames += 1
            assembled.append(try receiver.ingest(frame))
        }
        #expect(frames == (data.count + maxPayload - 1) / maxPayload)
        #expect(assembled == data)
        #expect(receiver.remainingBytes == 0)
        try receiver.finish()
        #expect(receiver.finished)
        #expect(throws: StageError.self) { try receiver.finish() }
        #expect(throws: StageError.self) { _ = try receiver.ingest(Data(repeating: 0, count: 200)) }
    }

    @Test func everyBitFlipInSmallFrameIsRefused() throws {
        let stream = UUID()
        let data = payload(24)
        var encoder = try StageHandoffEncoder(data: data, kind: .activation, streamID: stream,
                                              epoch: 3, boundary: 20, maxPayloadBytes: 1024)
        let frame = try #require(try encoder.nextFrame())
        for index in 0..<frame.count {
            for bit in 0..<8 {
                var damaged = frame
                damaged[index] ^= UInt8(1 << bit)
                #expect(throws: StageError.self) {
                    _ = try StageHandoffCodec.decode(damaged)
                }
            }
        }
        var truncated = frame
        truncated.removeLast()
        #expect(throws: StageError.self) { _ = try StageHandoffCodec.decode(truncated) }
        var extended = frame
        extended.append(0)
        #expect(throws: StageError.self) { _ = try StageHandoffCodec.decode(extended) }
    }

    @Test func receiverRefusesAnotherStreamEpochCutKindOrOrder() throws {
        let stream = UUID()
        let other = UUID()
        let data = payload(200)
        func frames(stream: UUID = stream, kind: StageHandoffKind = .activation, epoch: UInt64 = 4,
                    boundary: UInt16 = 20, chunk: Int = 50) throws -> [Data] {
            var encoder = try StageHandoffEncoder(data: data, kind: kind, streamID: stream, epoch: epoch,
                                                  boundary: boundary, maxPayloadBytes: chunk)
            var result: [Data] = []
            while let frame = try encoder.nextFrame() { result.append(frame) }
            return result
        }
        let good = try frames()
        #expect(good.count == 4)
        for (name, badFrames) in [
            ("stream", try frames(stream: other)),
            ("kind", try frames(kind: .kvSnapshot)),
            ("epoch", try frames(epoch: 5)),
            ("boundary", try frames(boundary: 19)),
        ] {
            var receiver = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20)
            #expect(throws: StageError.self) {
                _ = try receiver.ingest(badFrames[0])
            }
            _ = name
        }
        var receiver = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20)
        _ = try receiver.ingest(good[0])
        #expect(throws: StageError.self) { _ = try receiver.ingest(good[0]) }
        #expect(throws: StageError.self) { _ = try receiver.ingest(good[2]) }
        _ = try receiver.ingest(good[1])
        _ = try receiver.ingest(good[2])
        _ = try receiver.ingest(good[3])
        try receiver.finish()
    }

    @Test func resumeContinuesContiguousSegmentsAndAbortIsIdempotent() throws {
        let stream = UUID()
        let data = payload(1000)
        var encoder = try StageHandoffEncoder(data: data, kind: .recurrentState, streamID: stream,
                                              epoch: 12, boundary: 10, maxPayloadBytes: 128)
        var all: [Data] = []
        while let frame = try encoder.nextFrame() { all.append(frame) }
        var first = try StageHandoffReceiver(kind: .recurrentState, streamID: stream, epoch: 12,
                                             boundary: 10, maxPayloadBytes: 128)
        var received = Data()
        for frame in all.prefix(3) { received.append(try first.ingest(frame)) }
        #expect(received.count == 384)
        first.abort()
        first.abort()
        #expect(first.aborted)
        #expect(throws: StageError.self) { _ = try first.ingest(all[3]) }
        var resumed = try StageHandoffReceiver(kind: .recurrentState, streamID: stream, epoch: 12,
                                               boundary: 10, maxPayloadBytes: 128,
                                               expectedTotalBytes: 1000, resumeOffset: 384, firstSequence: 3)
        for frame in all.dropFirst(3) { received.append(try resumed.ingest(frame)) }
        try resumed.finish()
        #expect(received == data)
        #expect(resumed.remainingBytes == 0)
    }

    @Test func oversizedAndEmptyPayloadsAreRefused() throws {
        let encoderData = payload(100)
        #expect(throws: StageError.self) {
            _ = try StageHandoffEncoder(data: Data(), kind: .activation, epoch: 1, boundary: 1)
        }
        #expect(throws: StageError.self) {
            _ = try StageHandoffEncoder(data: encoderData, kind: .activation, epoch: 1, boundary: 1, maxPayloadBytes: 0)
        }
        let header = StageHandoffHeader(
            kind: .token, epoch: 1, boundary: 1, streamID: UUID(), sequence: 0, offset: 0,
            totalBytes: UInt64(StageHandoffHeader.maximumPayloadBytes + 1),
            payloadBytes: UInt32(StageHandoffHeader.maximumPayloadBytes + 1),
            digest: Data(repeating: 0, count: 32))
        #expect(throws: StageError.self) {
            _ = try StageHandoffCodec.encode(header: header, payload: Data(count: StageHandoffHeader.maximumPayloadBytes + 1))
        }
        #expect(throws: StageError.self) {
            _ = try StageHandoffReceiver(kind: .token, streamID: UUID(), epoch: 1, boundary: 1,
                                         expectedTotalBytes: StageHandoffHeader.maximumTotalBytes + 1)
        }
    }

    @Test func suppliedDigestMustMatchOrBeOmitted() throws {
        let stream = UUID()
        let data = payload(32)
        let base = StageHandoffHeader(
            kind: .activation, epoch: 1, boundary: 2, streamID: stream, sequence: 0, offset: 0,
            totalBytes: 32, payloadBytes: 32)
        let encoded = try StageHandoffCodec.encode(header: base, payload: data)
        let decoded = try StageHandoffCodec.decode(encoded)
        #expect(decoded.header.digest.count == 32)
        _ = try StageHandoffCodec.encode(header: decoded.header, payload: data)
        let wrong = StageHandoffHeader(
            kind: .activation, epoch: 1, boundary: 2, streamID: stream, sequence: 0, offset: 0,
            totalBytes: 32, payloadBytes: 32, digest: Data(repeating: 0xff, count: 32))
        #expect(throws: StageError.self) {
            _ = try StageHandoffCodec.encode(header: wrong, payload: data)
        }
    }

    @Test func receiverRefusesChangedTotalEarlyFinishAndResumeMismatch() throws {
        let stream = UUID()
        let data = payload(200)
        var encoder = try StageHandoffEncoder(data: data, kind: .activation, streamID: stream,
                                              epoch: 4, boundary: 20, maxPayloadBytes: 50)
        var frames: [Data] = []
        while let frame = try encoder.nextFrame() { frames.append(frame) }
        #expect(frames.count == 4)

        var receiver = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20,
                                                expectedTotalBytes: 200)
        _ = try receiver.ingest(frames[0])
        let original = try StageHandoffCodec.decode(frames[1])
        let changedTotal = StageHandoffHeader(
            kind: .activation, epoch: 4, boundary: 20, streamID: stream, sequence: 1, offset: 50,
            totalBytes: 201, payloadBytes: 50)
        let changedFrame = try StageHandoffCodec.encode(header: changedTotal, payload: original.payload)
        #expect(throws: StageError.self) { _ = try receiver.ingest(changedFrame) }
        #expect(throws: StageError.self) { try receiver.finish() }
        for frame in frames.dropFirst() { _ = try receiver.ingest(frame) }
        try receiver.finish()

        var resumed = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20,
                                               expectedTotalBytes: 200, resumeOffset: 50, firstSequence: 1)
        _ = try resumed.ingest(frames[1])
        _ = try resumed.ingest(frames[2])
        _ = try resumed.ingest(frames[3])
        try resumed.finish()

        var offsetMismatch = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20,
                                                      expectedTotalBytes: 200, resumeOffset: 60, firstSequence: 1)
        #expect(throws: StageError.self) { _ = try offsetMismatch.ingest(frames[1]) }
        var sequenceMismatch = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20,
                                                        expectedTotalBytes: 200, resumeOffset: 50, firstSequence: 2)
        #expect(throws: StageError.self) { _ = try sequenceMismatch.ingest(frames[1]) }
        var totalMismatch = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20,
                                                     expectedTotalBytes: 199)
        #expect(throws: StageError.self) { _ = try totalMismatch.ingest(frames[0]) }
        #expect(throws: StageError.self) {
            _ = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4, boundary: 20,
                                         expectedTotalBytes: 50, resumeOffset: 50)
        }
    }

    @Test func streamsThatExceedSequenceSpaceAreRefused() throws {
        #expect(StageHandoffEncoder.frameCount(byteCount: StageHandoffHeader.maximumTotalBytes,
                                               maxPayloadBytes: 1) > StageHandoffEncoder.maximumFrameCount)
        #expect(StageHandoffEncoder.frameCount(byteCount: StageHandoffHeader.maximumTotalBytes,
                                               maxPayloadBytes: 1024) <= StageHandoffEncoder.maximumFrameCount)
        let stream = UUID()
        let mid = StageHandoffHeader(
            kind: .activation, epoch: 1, boundary: 2, streamID: stream, sequence: UInt32.max,
            offset: 10, totalBytes: 100, payloadBytes: 10)
        let midFrame = try StageHandoffCodec.encode(header: mid, payload: payload(10))
        var continuing = try StageHandoffReceiver(
            kind: .activation, streamID: stream, epoch: 1, boundary: 2, maxPayloadBytes: 16,
            expectedTotalBytes: 100, resumeOffset: 10, firstSequence: UInt32.max)
        #expect(throws: StageError.self) { _ = try continuing.ingest(midFrame) }
        #expect(continuing.remainingBytes == 90)

        let last = StageHandoffHeader(
            kind: .activation, epoch: 1, boundary: 2, streamID: stream, sequence: UInt32.max,
            offset: 10, totalBytes: 20, payloadBytes: 10)
        let lastFrame = try StageHandoffCodec.encode(header: last, payload: payload(10))
        var finishing = try StageHandoffReceiver(
            kind: .activation, streamID: stream, epoch: 1, boundary: 2, maxPayloadBytes: 16,
            expectedTotalBytes: 20, resumeOffset: 10, firstSequence: UInt32.max)
        _ = try finishing.ingest(lastFrame)
        try finishing.finish()
        #expect(finishing.finished)
    }

    @Test func oversizedStateStreamRefusesBeforeReplay() throws {
        let stream = UUID()
        let small = payload(64)
        var encoder = try StageHandoffEncoder(data: small, kind: .kvSnapshot, streamID: stream,
                                              epoch: 1, boundary: 5, maxPayloadBytes: 32)
        var receiver = try StageHandoffReceiver(kind: .kvSnapshot, streamID: stream, epoch: 1, boundary: 5,
                                                maxPayloadBytes: 16)
        let frame = try #require(try encoder.nextFrame())
        #expect(throws: StageError.self) { _ = try receiver.ingest(frame) }
    }
}
