// Copyright © 2026 Eigen Labs.
import CMediaDecoderSandbox
import DarkbloomMediaCodecs
import DarkbloomMediaDecoderProtocol
import Foundation

/// The helper's request handling, apart from its process setup so tests can
/// drive it in process. One helper serves one request's media: stills, or a
/// single video whose frames it decodes on demand.
public final class MediaDecoderService {
    /// The longest request the helper reads. The provider bounds media far
    /// below this; the bound only stops a broken length from allocating.
    public static let maxRequestBytes = 512 << 20

    private var video: VideoDecodeSession?

    public init() {}

    /// Serves requests until the provider closes the socket.
    public func serve(_ channel: MediaDecoderChannel) throws {
        while true {
            let message: Data
            do {
                message = try channel.receive(maxLength: Self.maxRequestBytes)
            } catch MediaDecoderChannel.ChannelError.closed {
                return
            }
            let reply: MediaDecoderReply
            do {
                reply = handle(try MediaDecoderCoding.decodeRequest(message))
            } catch {
                reply = .failure(.protocolViolation)
            }
            try channel.send(MediaDecoderCoding.encode(reply))
            if case .failure(.protocolViolation) = reply { return }
        }
    }

    public func handle(_ request: MediaDecoderRequest) -> MediaDecoderReply {
        switch request {
        case .decodeStill(let format, let data, let maxPixels, let threads):
            return Self.decodeStill(format: format, data: data, maxPixels: maxPixels, threads: threads)
        case .openVideo(let track, let threads):
            guard video == nil else { return .failure(.protocolViolation) }
            do {
                video = try VideoDecodeSession(track: track, threads: threads)
                return .videoOpened
            } catch let status as MediaDecoderStatus {
                return .failure(status)
            } catch {
                return .failure(.invalid)
            }
        case .sandboxStatus:
            return .sandboxStatus(MediaDecoderProcess.sandboxStatus())
        case .videoFrame(let index):
            guard let video else { return .failure(.protocolViolation) }
            do {
                return .videoFrame(try video.frame(at: Int(index)))
            } catch let status as MediaDecoderStatus {
                return .failure(status)
            } catch {
                return .failure(.invalid)
            }
        }
    }

    static func decodeStill(format: StillImageFormat, data: Data, maxPixels: UInt64, threads: UInt32)
        -> MediaDecoderReply
    {
        var image = dmd_image()
        defer { dmd_image_free(&image) }
        let status = data.withUnsafeBytes { bytes in
            let base = bytes.bindMemory(to: UInt8.self).baseAddress
            switch format {
            case .heif: return dmd_decode_heif(base, bytes.count, maxPixels, Int32(threads), &image)
            case .avif: return dmd_decode_avif(base, bytes.count, maxPixels, Int32(threads), &image)
            }
        }
        guard status == DMD_OK, let pixels = image.pixels else {
            return .failure(MediaDecoderStatus(status))
        }
        let rowBytes = Int(image.width) * 4
        var packed = Data(count: rowBytes * Int(image.height))
        packed.withUnsafeMutableBytes { destination in
            for row in 0 ..< Int(image.height) {
                (destination.baseAddress! + row * rowBytes).copyMemory(
                    from: pixels + row * image.bytes_per_row, byteCount: rowBytes)
            }
        }
        let icc = image.icc.map { Data(bytes: $0, count: image.icc_size) }
        let points = image.has_cicp != 0
            ? ColorCodePoints(
                primaries: image.cicp.color_primaries, transfer: image.cicp.transfer_characteristics,
                matrix: image.cicp.matrix_coefficients, fullRange: image.cicp.full_range != 0)
            : nil
        return .still(
            DecodedStill(
                width: image.width, height: image.height, hasAlpha: image.has_alpha != 0, iccProfile: icc,
                codePoints: points, pixels: packed))
    }
}

extension MediaDecoderStatus {
    init(_ status: dmd_status) {
        switch status {
        case DMD_ERROR_LIMIT: self = .limit
        case DMD_ERROR_UNSUPPORTED: self = .unsupported
        case DMD_ERROR_MEMORY: self = .memory
        default: self = .invalid
        }
    }
}
