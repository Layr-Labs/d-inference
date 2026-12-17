import Foundation
import ImageIO

/// The image types whose ImageIO decode runs inside this process.
///
/// ImageIO hands some types to a system service: HEIC and AVIF frames go to
/// VideoToolbox's decoder service (`com.apple.coremedia.videodecoder`), as
/// does every video decode. A process reaches such a service by name through
/// its bootstrap port, which the program that launched it chose
/// (`docs/threat-model.yaml`, T-063). Identifying the type reads only the
/// signature, and both that and a header read stay in process for every type.
///
/// Decoding the other types is a known gap: no build refuses them
/// (`refusesOtherTypesInReleaseBuilds` is off). Every decode site already
/// asks `refusal(for:)` first, so turning the policy on is a one-line change.
public enum InProcessImageTypes {
    /// ImageIO's type identifiers (`CGImageSourceGetType`) for JPEG, PNG, WebP,
    /// GIF, BMP, TIFF and JPEG 2000. Adding one needs an observation that
    /// ImageIO decodes it without starting an XPC service for the process
    /// (`InProcessImageDecodeTests`).
    public static let identifiers: Set<String> = [
        "public.jpeg", "public.png", "org.webmproject.webp", "com.compuserve.gif", "com.microsoft.bmp",
        "public.tiff", "public.jpeg-2000",
    ]

    /// Fixed text for a refused type; it never names request content.
    public static let refusalDetail = "images must be JPEG, PNG, WebP, GIF, BMP, TIFF or JPEG 2000"

    /// Whether a release build refuses an image of any other type before
    /// decoding it. Off: release builds decode HEIC and AVIF in the system
    /// service, an accepted residual (T-063).
    public static let refusesOtherTypesInReleaseBuilds = false

    /// Local and test builds never refuse; a release build refuses only when
    /// `refusesOtherTypesInReleaseBuilds` is on.
    public static var enforcedInThisBuild: Bool {
        #if DEBUG
        return false
        #else
        return refusesOtherTypesInReleaseBuilds
        #endif
    }

    public enum Refusal: Equatable, Sendable {
        /// ImageIO recognizes no image type in the bytes.
        case unrecognized
        /// ImageIO recognizes a type it may decode outside this process.
        case notDecodedInProcess
    }

    /// ImageIO's type for `data`, from its signature alone; nil when ImageIO
    /// recognizes none.
    public static func typeIdentifier(of data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                                                       [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return CGImageSourceGetType(source) as String?
    }

    /// Why `data` may not be decoded here, or nil when it may.
    public static func refusal(for data: Data, enforced: Bool = enforcedInThisBuild) -> Refusal? {
        guard enforced else { return nil }
        return refusal(typeIdentifier: typeIdentifier(of: data))
    }

    /// The enforced verdict for a type ImageIO reported (nil when it reported none).
    public static func refusal(typeIdentifier: String?) -> Refusal? {
        guard let typeIdentifier else { return .unrecognized }
        return identifiers.contains(typeIdentifier) ? nil : .notDecodedInProcess
    }
}
