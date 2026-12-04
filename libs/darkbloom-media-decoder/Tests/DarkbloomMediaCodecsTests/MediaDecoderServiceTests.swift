// Copyright © 2026 Eigen Labs.
import DarkbloomMediaDecoderProtocol
@testable import DarkbloomMediaDecoderService
import Darwin
import Foundation
import Testing

struct MediaDecoderServiceTests {
    static func description(of track: CodecReadingTests.Track) -> VideoTrackDescription {
        let codec: VideoCodec = switch track.codec.rawValue {
        case 1: .h264
        case 2: .hevc
        default: .av1
        }
        return VideoTrackDescription(
            codec: codec, configuration: track.configuration, width: track.width, height: track.height,
            matrix: .bt709, fullRange: false,
            samples: track.samples.map { VideoSample(data: $0.data, presentationTime: $0.pts, isSync: $0.isSync) })
    }

    /// The gray block's level in a BGRA frame of the 128 x 72 fixtures.
    static func blockLevel(_ frame: Data) -> Int { Int(frame[(36 * 128 + 64) * 4 + 2]) }

    @Test func messagesRoundTrip() throws {
        let track = VideoTrackDescription(
            codec: .hevc, configuration: Data([1, 2, 3]), width: 64, height: 32, matrix: .bt601, fullRange: true,
            samples: [
                VideoSample(data: Data([9, 9]), presentationTime: -5, isSync: true),
                VideoSample(data: Data(), presentationTime: 7, isSync: false),
            ])
        let requests: [MediaDecoderRequest] = [
            .decodeStill(format: .avif, data: Data([0xff, 0]), maxPixels: 1 << 40, threads: 3),
            .openVideo(track, threads: 2),
            .videoFrame(presentationIndex: 41),
        ]
        for request in requests {
            #expect(try MediaDecoderCoding.decodeRequest(MediaDecoderCoding.encode(request)) == request)
        }
        let replies: [MediaDecoderReply] = [
            .failure(.limit),
            .still(DecodedStill(width: 1, height: 2, hasAlpha: true, iccProfile: Data([4]), codePoints: nil,
                                pixels: Data(count: 8))),
            .still(DecodedStill(width: 1, height: 1, hasAlpha: false, iccProfile: nil,
                                codePoints: ColorCodePoints(primaries: 1, transfer: 13, matrix: 6, fullRange: true),
                                pixels: Data(count: 4))),
            .videoOpened,
            .videoFrame(Data([1, 2, 3, 4])),
        ]
        for reply in replies {
            #expect(try MediaDecoderCoding.decodeReply(MediaDecoderCoding.encode(reply)) == reply)
        }
    }

    @Test func malformedMessagesAreRefused() {
        let still = MediaDecoderCoding.encode(.videoFrame(presentationIndex: 1))
        #expect(throws: MediaDecoderCoding.DecodingError.malformed) {
            try MediaDecoderCoding.decodeRequest(still + Data([0]))
        }
        #expect(throws: MediaDecoderCoding.DecodingError.malformed) { try MediaDecoderCoding.decodeRequest(Data([9])) }
        // A still whose pixel bytes don't match its size.
        var reply = MediaDecoderCoding.encode(
            .still(DecodedStill(width: 2, height: 2, hasAlpha: false, iccProfile: nil, codePoints: nil,
                                pixels: Data(count: 16))))
        reply.removeLast(4)
        reply.replaceSubrange(reply.count - 20 ..< reply.count - 12, with: withUnsafeBytes(of: UInt64(12).littleEndian) { Data($0) })
        #expect(throws: MediaDecoderCoding.DecodingError.malformed) { try MediaDecoderCoding.decodeReply(reply) }
        // A sample count the message cannot hold.
        var open = MediaDecoderCoding.encode(
            .openVideo(VideoTrackDescription(codec: .h264, configuration: Data(), width: 1, height: 1, matrix: .bt709,
                                             fullRange: false, samples: []), threads: 1))
        open.replaceSubrange(open.count - 4 ..< open.count, with: Data([0xff, 0xff, 0xff, 0x7f]))
        #expect(throws: MediaDecoderCoding.DecodingError.malformed) { try MediaDecoderCoding.decodeRequest(open) }
    }

    /// Frames asked for out of order: forward steps continue decoding, backward
    /// ones restart at the right sync sample.
    @Test(arguments: ["h264-bframes.mp4", "hevc-bframes.mov", "av1.mp4"])
    func videoFramesInAnyOrder(name: String) async throws {
        let track = try await CodecReadingTests.readTrack(name)
        let service = MediaDecoderService()
        #expect(service.handle(.openVideo(Self.description(of: track), threads: 2)) == .videoOpened)
        for index in [0, 5, 11, 3, 3, 10, 0, 6, 7] {
            guard case .videoFrame(let frame) = service.handle(.videoFrame(presentationIndex: UInt32(index))) else {
                Issue.record("frame \(index) failed")
                continue
            }
            #expect(frame.count == 128 * 72 * 4)
            #expect(abs(Self.blockLevel(frame) - (16 + 19 * index)) <= 8, "frame \(index)")
        }
        #expect(service.handle(.videoFrame(presentationIndex: 12)) == .failure(.invalid))
        #expect(service.handle(.openVideo(Self.description(of: track), threads: 1)) == .failure(.protocolViolation))
    }

    @Test func frameBeforeOpenIsAProtocolViolation() {
        #expect(MediaDecoderService().handle(.videoFrame(presentationIndex: 0)) == .failure(.protocolViolation))
    }

    @Test func oversizedVideoIsRefused() async throws {
        var description = Self.description(of: try await CodecReadingTests.readTrack("h264-bframes.mp4"))
        description.width = 16384
        description.height = 8192
        #expect(MediaDecoderService().handle(.openVideo(description, threads: 1)) == .failure(.limit))
    }

    /// The serve loop over a socket pair, as the helper runs it: one reply per
    /// request, and a malformed request ends the session.
    @Test func serveLoopAnswersThenStopsOnAViolation() throws {
        var pair: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[0]) }
        let helperEnd = pair[1]
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? MediaDecoderService().serve(MediaDecoderChannel(descriptor: helperEnd))
            close(helperEnd)
            done.signal()
        }
        let channel = MediaDecoderChannel(descriptor: pair[0])
        let heic = try CodecReadingTests.fixture("quadrants.heic")
        try channel.send(MediaDecoderCoding.encode(.decodeStill(format: .heif, data: heic, maxPixels: 1 << 20,
                                                                 threads: 1)))
        let reply = try MediaDecoderCoding.decodeReply(try channel.receive(maxLength: 1 << 20))
        guard case .still(let still) = reply else {
            Issue.record("expected a still, got \(reply)")
            return
        }
        #expect(still.width == 128 && still.height == 72)
        try channel.send(Data([0x42]))
        #expect(try MediaDecoderCoding.decodeReply(try channel.receive(maxLength: 64)) == .failure(.protocolViolation))
        done.wait()
        #expect(throws: MediaDecoderChannel.ChannelError.closed) { try channel.receive(maxLength: 64) }
    }
}
