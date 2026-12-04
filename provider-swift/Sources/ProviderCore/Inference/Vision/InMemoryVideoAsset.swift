// Copyright © 2026 Eigen Labs.

@preconcurrency import AVFoundation
import Foundation
import MLXLMCommon

/// An `AVURLAsset` whose bytes are served from memory, for the provider's own
/// readers: the Super video reader and the demuxer of the isolated video
/// decoder (`IsolatedVideoDemux`). The SDK's `MemoryBackedVideoAsset`
/// validates the same bytes in `MediaIngest.decodeVideo` but keeps its asset
/// package-private, so the provider owns this copy. It keeps the asset,
/// loader, bytes and delegate queue alive together (the resource loader holds
/// its delegate weakly); the custom URL is never backed by a file or network
/// resource.
final class InMemoryVideoAsset: @unchecked Sendable {
    private let asset: AVURLAsset
    private let loader: InMemoryVideoResourceLoader
    private let queue: DispatchQueue

    var byteCount: Int { loader.bytes.count }
    /// The QuickTime or MP4 type hint, by `contentType(of:)`.
    let contentType: AVFileType

    /// `data` must already have passed `MemoryBackedVideoAsset`'s container
    /// check; the same rule (`contentType(of:)`) chooses its type hint.
    convenience init(videoData data: Data) throws {
        try self.init(bytes: .data(data), contentType: try Self.contentType(of: data))
    }

    /// The proxy movie of the isolated video decoder, whose frames the helper
    /// decodes as AVFoundation reads them.
    convenience init(proxy: IsolatedVideoProxy) throws {
        try self.init(bytes: .proxy(proxy), contentType: proxy.contentType)
    }

    private init(bytes: InMemoryVideoBytes, contentType: AVFileType) throws {
        let token = UUID().uuidString.lowercased()
        guard let url = URL(string: "darkbloom-super-video://\(token)/asset.\(contentType == .mov ? "mov" : "mp4")")
        else { throw NemotronSuperVideoDecode.Failure.invalidVideo }
        self.contentType = contentType
        loader = InMemoryVideoResourceLoader(bytes: bytes, url: url, contentType: contentType.rawValue)
        queue = DispatchQueue(label: "ai.darkbloom.super-video.\(token)", qos: .userInitiated)
        asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ])
        asset.resourceLoader.setDelegate(loader, queue: queue)
    }

    /// Runs `operation` while this owner, and so the loader and bytes, stay
    /// alive. Once a proxy read has failed, it throws even if `operation` returned.
    func withAsset<Result>(_ operation: (AVURLAsset) async throws -> Result) async throws -> Result {
        defer { withExtendedLifetime(self) {} }
        try throwIfProxyReadFailed()
        let result = try await operation(asset)
        try throwIfProxyReadFailed()
        return result
    }

    /// The asset for a reader that retains this owner for its whole lifetime.
    /// That reader calls `throwIfProxyReadFailed()` before it uses a frame.
    var retainedAsset: AVURLAsset { asset }

    /// AVFoundation fills an uncompressed frame it could not read with blank
    /// or partial bytes and reports success, so a proxy movie that failed a
    /// read fails every later use, as the reader failure of that read.
    func throwIfProxyReadFailed() throws {
        guard let failure = loader.failedProxyRead else { return }
        throw VideoReaderFailure(status: AVAssetReader.Status.failed.rawValue, error: failure)
    }

    /// The container rule of the SDK's `MemoryBackedVideoAsset`, which keeps
    /// it package-private: the top-level atoms must tile the data; an `ftyp`
    /// atom anywhere among them gives QuickTime for major brand `qt  ` and MP4
    /// for any other, and without one a legacy QuickTime movie holds `moov`
    /// and `mdat`.
    static func contentType(of data: Data) throws -> AVFileType {
        func integer(at offset: Int, bytes: Int) -> UInt64? {
            guard offset >= 0, bytes <= data.count - offset else { return nil }
            let start = data.startIndex + offset
            return data[start ..< start + bytes].reduce(0) { $0 << 8 | UInt64($1) }
        }
        // Big-endian four-character codes.
        let ftyp: UInt64 = 0x6674_7970, moov: UInt64 = 0x6D6F_6F76, mdat: UInt64 = 0x6D64_6174
        let quickTimeBrand: UInt64 = 0x7174_2020
        let invalid = NemotronSuperVideoDecode.Failure.invalidVideo
        var offset = 0
        var brand: UInt64?
        var sawMovie = false, sawMedia = false
        while offset < data.count {
            let remaining = data.count - offset
            guard remaining >= 8, let size = integer(at: offset, bytes: 4), let type = integer(at: offset + 4, bytes: 4)
            else { throw invalid }
            let header = size == 1 ? 16 : 8
            let atom: Int
            switch size {
            case 0: atom = remaining
            case 1:
                guard let extended = integer(at: offset + 8, bytes: 8), extended >= 16, extended <= UInt64(remaining)
                else { throw invalid }
                atom = Int(extended)
            default:
                guard size >= 8, size <= UInt64(remaining) else { throw invalid }
                atom = Int(size)
            }
            switch type {
            case ftyp:
                guard brand == nil, size != 0, atom >= header + 8, let major = integer(at: offset + header, bytes: 4)
                else { throw invalid }
                brand = major
            case moov: sawMovie = true
            case mdat: sawMedia = true
            default: break
            }
            offset += atom
        }
        if let brand { return brand == quickTimeBrand ? .mov : .mp4 }
        guard sawMovie, sawMedia else { throw invalid }
        return .mov
    }
}

/// Bytes held in memory, or produced by the proxy movie on demand.
private enum InMemoryVideoBytes: @unchecked Sendable {
    case data(Data)
    case proxy(IsolatedVideoProxy)

    var count: Int {
        switch self {
        case .data(let data): data.count
        case .proxy(let proxy): proxy.byteCount
        }
    }

    func bytes(in range: Range<Int>) throws -> Data {
        switch self {
        case .data(let data):
            data[data.index(data.startIndex, offsetBy: range.lowerBound) ..< data.index(
                data.startIndex, offsetBy: range.upperBound)]
        case .proxy(let proxy): try proxy.bytes(in: range)
        }
    }
}

private final class InMemoryVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate,
    @unchecked Sendable {
    let bytes: InMemoryVideoBytes
    private let url: URL
    private let contentType: String
    private let lock = NSLock()
    private var firstFailedProxyRead: (any Error)?

    var failedProxyRead: (any Error)? { lock.withLock { firstFailedProxyRead } }

    /// Bytes are served in pieces of this size, so one long read of the proxy
    /// never produces its frames at once and stops when AVFoundation cancels it.
    private static let pieceBytes = 8 << 20

    init(bytes: InMemoryVideoBytes, url: URL, contentType: String) {
        self.bytes = bytes
        self.url = url
        self.contentType = contentType
        super.init()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard loadingRequest.request.url == url else {
            loadingRequest.finishLoading(with: NemotronSuperVideoDecode.Failure.invalidVideo)
            return true
        }
        if let information = loadingRequest.contentInformationRequest {
            information.contentType = contentType
            information.contentLength = Int64(bytes.count)
            information.isByteRangeAccessSupported = true
            if case .proxy = bytes { information.isEntireLengthAvailableOnDemand = true }
        }
        guard let request = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        // A request past the end is clamped to it; a negative, overflowing or
        // wholly out-of-resource range fails the load.
        let length = Int64(bytes.count)
        let start = max(request.requestedOffset, request.currentOffset)
        let (requestedEnd, overflow) = request.requestedOffset.addingReportingOverflow(Int64(request.requestedLength))
        let end = request.requestsAllDataToEndOfResource ? length : min(requestedEnd, length)
        guard request.requestedOffset >= 0, request.requestedLength >= 0, start >= 0, start <= length,
            request.requestsAllDataToEndOfResource || (!overflow && requestedEnd >= start)
        else {
            loadingRequest.finishLoading(with: NemotronSuperVideoDecode.Failure.invalidVideo)
            return true
        }
        do {
            var position = Int(start)
            while position < Int(end), !loadingRequest.isCancelled {
                let next = min(Int(end), position + Self.pieceBytes)
                request.respond(with: try bytes.bytes(in: position ..< next))
                position = next
            }
        } catch {
            if case .proxy = bytes {
                lock.withLock { if firstFailedProxyRead == nil { firstFailedProxyRead = error } }
            }
            loadingRequest.finishLoading(with: NemotronSuperVideoDecode.Failure.invalidVideo)
            return true
        }
        loadingRequest.finishLoading()
        return true
    }
}
