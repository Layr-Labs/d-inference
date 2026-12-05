// Copyright © 2026 Eigen Labs.
import DarkbloomMediaCodecs
import DarkbloomMediaDecoderProtocol
import Foundation

/// Decodes the frames of one video track on demand. Frames are asked for by
/// presentation position; the session decodes forward from where it stands
/// when that reaches the frame, and otherwise restarts at the sync sample the
/// frame depends on.
final class VideoDecodeSession {
    /// The largest frame (pixels) a session decodes: 8192 x 8192.
    static let maxFramePixels: UInt64 = 1 << 26

    private let track: VideoTrackDescription
    private let decoder: OpaquePointer
    /// Decode indices of the samples, in presentation order.
    private let presentationOrder: [Int]
    /// Where decoding last restarted, and the next sample to send.
    private var cursorStart: Int?
    private var nextSend = 0
    private var finished = false
    /// The latest presentation time released since the restart.
    private var lastReleased = Int64.min

    init(track: VideoTrackDescription, threads: UInt32) throws {
        guard track.width > 0, track.height > 0,
            UInt64(track.width) * UInt64(track.height) <= Self.maxFramePixels
        else { throw MediaDecoderStatus.limit }
        guard !track.samples.isEmpty, track.samples[0].isSync,
            Set(track.samples.map(\.presentationTime)).count == track.samples.count
        else { throw MediaDecoderStatus.invalid }
        var decoder: OpaquePointer?
        let status = track.configuration.withUnsafeBytes { bytes in
            dmd_video_open(
                dmd_codec(UInt32(track.codec.rawValue)), bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                track.width, track.height, dmd_matrix(UInt32(track.matrix.rawValue)), track.fullRange ? 1 : 0,
                Int32(max(threads, 1)), &decoder)
        }
        guard status == DMD_OK, let decoder else { throw MediaDecoderStatus(status) }
        self.track = track
        self.decoder = decoder
        self.presentationOrder = track.samples.indices.sorted {
            track.samples[$0].presentationTime < track.samples[$1].presentationTime
        }
    }

    deinit {
        dmd_video_close(decoder)
    }

    var frameBytes: Int { Int(track.width) * Int(track.height) * 4 }

    func frame(at presentationIndex: Int) throws -> Data {
        guard presentationOrder.indices.contains(presentationIndex) else { throw MediaDecoderStatus.invalid }
        let target = presentationOrder[presentationIndex]
        let targetTime = track.samples[target].presentationTime
        let start = syncStart(for: target)
        let reachable = (cursorStart.map { $0 <= start } ?? false) && start <= nextSend && lastReleased < targetTime
        if !reachable {
            dmd_video_reset(decoder)
            cursorStart = start
            nextSend = start
            finished = false
            lastReleased = .min
        }
        dmd_video_skip_before(decoder, targetTime)
        let base = nextSend
        let floors = laterFloors(from: base, notBefore: targetTime)
        while true {
            if let frame = try receive(until: targetTime) { return frame }
            if nextSend < track.samples.count {
                let sample = track.samples[nextSend]
                let status = sample.data.withUnsafeBytes { bytes in
                    dmd_video_send(
                        decoder, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, sample.presentationTime,
                        floors[nextSend - base])
                }
                nextSend += 1
                guard status == DMD_OK else { throw MediaDecoderStatus(status) }
            } else if !finished {
                finished = true
                let status = dmd_video_finish(decoder)
                guard status == DMD_OK else { throw MediaDecoderStatus(status) }
            } else {
                // Every sample went in and the frame never came out.
                throw MediaDecoderStatus.invalid
            }
        }
    }

    /// Releases decoded frames up to `targetTime`; the target's pixels when it
    /// comes out.
    private func receive(until targetTime: Int64) throws -> Data? {
        while true {
            var bgra: UnsafePointer<UInt8>?
            var time: Int64 = 0
            let result = dmd_video_receive(decoder, &bgra, &time)
            if result < 0 { throw MediaDecoderStatus(dmd_status(UInt32(-result))) }
            if result == 0 { return nil }
            lastReleased = time
            if time == targetTime {
                guard let bgra else { throw MediaDecoderStatus.invalid }
                return Data(bytes: bgra, count: frameBytes)
            }
            // The target was dropped (a damaged picture the decoder suppressed).
            if time > targetTime { throw MediaDecoderStatus.invalid }
        }
    }

    /// The last sync sample at or before `target` in decode order that also
    /// presents no later than it. A leading picture (presented before its sync
    /// sample) needs the previous one.
    private func syncStart(for target: Int) -> Int {
        let targetTime = track.samples[target].presentationTime
        var index = target
        while index > 0 {
            let sample = track.samples[index]
            if sample.isSync && sample.presentationTime <= targetTime { return index }
            index -= 1
        }
        return 0
    }

    /// For each sample from `first` on, the earliest presentation time at or
    /// after `floor` among the samples after it (`Int64.max` when none).
    private func laterFloors(from first: Int, notBefore floor: Int64) -> [Int64] {
        let count = track.samples.count
        var floors = [Int64](repeating: .max, count: max(count - first, 0))
        var earliest = Int64.max
        var index = count - 1
        while index >= first {
            floors[index - first] = earliest
            let time = track.samples[index].presentationTime
            if time >= floor { earliest = min(earliest, time) }
            index -= 1
        }
        return floors
    }
}
