/// Padding for a response frame's plaintext, applied before it is sealed, so
/// the sealed frame's length shows the bucket it falls in, not the length of
/// the text it carries.
///
/// A padded plaintext is the frame, one `0x80` byte, then zero bytes up to
/// `paddedLength` (ISO/IEC 7816-4 padding). The marker is the last non-zero
/// byte whatever the frame holds, so the reader strips everything from the
/// last non-zero byte on and refuses a plaintext whose last non-zero byte is
/// not `0x80`.
///
/// A provider pads only the frames of a request whose `inference_request`
/// asks for it (`response_padding`). A coordinator asks only a provider that
/// registered the same version, and only for a request whose frames it opens:
/// a blind request's frames are opened by the client, so they are never padded.
/// The coordinator's reader is `responsepad.Strip` (Go); the two must agree on
/// every length below.
enum ResponseFramePadding {
    /// `register.response_padding` and `inference_request.response_padding`.
    static let protocolVersion = 1

    static let marker: UInt8 = 0x80

    /// The smallest bucket. A streamed delta's frame is a few hundred bytes,
    /// most of it the same JSON for every delta of the request, so one bucket
    /// holds the few bytes a token adds.
    static let minimumBucket = 256

    /// The padded length of a frame of `count` bytes: `count + 1` (the marker)
    /// rounded up to a multiple of 256 bytes, or, past 8 KiB, to the Padmé
    /// granularity (`2^(E - ⌊log2 E⌋ - 1)` for `E = ⌊log2 L⌋`), which keeps the
    /// overhead at most 6.25% and leaks O(log log L) bits of a long frame's
    /// length.
    static func paddedLength(forFrameOf count: Int) -> Int {
        let length = count + 1
        let granularity = max(minimumBucket, padmeGranularity(length))
        return (length + granularity - 1) / granularity * granularity
    }

    /// `frame` followed by the marker and zero bytes to `paddedLength`.
    static func pad(_ frame: some Collection<UInt8>) -> [UInt8] {
        let length = paddedLength(forFrameOf: frame.count)
        var padded = [UInt8]()
        padded.reserveCapacity(length)
        padded.append(contentsOf: frame)
        padded.append(marker)
        padded.append(contentsOf: repeatElement(0, count: length - padded.count))
        return padded
    }

    /// Padmé's step for a length `length` (Nikitin et al., PURBs, PETS 2019).
    private static func padmeGranularity(_ length: Int) -> Int {
        guard length > 1 else { return 1 }
        let exponent = Int.bitWidth - 1 - length.leadingZeroBitCount
        let exponentBits = Int.bitWidth - 1 - exponent.leadingZeroBitCount + 1
        return 1 << max(0, exponent - exponentBits)
    }
}
