// swift-tools-version: 6.1

import PackageDescription

// Software decoders for request media that macOS decodes only in a system
// service (README.md): AVIF and AV1 video (dav1d, libavif), HEIC and HEVC
// video (libheif, libde265) and H.264 video (openh264). Only the sandboxed
// `darkbloom-media-decoder` helper links them; the provider links the wire
// protocol alone.
//
// The upstream sources are pinned submodules under `vendor/`, compiled through
// per-file wrappers in each target (`scripts/generate-wrappers.py`) with the
// configuration headers their own builds generate for macOS arm64.

/// Upstream code is built as its own release builds build it: optimized even in
/// a debug build (the decoders are unusably slow at -O0), warnings off.
let vendoredFlags: [CSetting] = [
    .define("NDEBUG"),
    .unsafeFlags(["-w"]),
    .unsafeFlags(["-O2"], .when(configuration: .debug)),
]
let vendoredCxxFlags: [CXXSetting] = [
    .define("NDEBUG"),
    .unsafeFlags(["-w"]),
    .unsafeFlags(["-O2"], .when(configuration: .debug)),
]

let package = Package(
    name: "darkbloom-media-decoder",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DarkbloomMediaCodecs", targets: ["DarkbloomMediaCodecs"]),
        .library(name: "DarkbloomMediaDecoderProtocol", targets: ["DarkbloomMediaDecoderProtocol"]),
        .library(name: "DarkbloomMediaDecoderService", targets: ["DarkbloomMediaDecoderService"]),
    ],
    targets: [
        // dav1d 1.5.5 (BSD-2-Clause): AV1, 8- and 16-bit, with its arm64 assembly.
        .target(
            name: "CDav1d",
            path: "Sources/CDav1d",
            cSettings: vendoredFlags + [
                .headerSearchPath("config"),
                .headerSearchPath("../../vendor/dav1d"),
                .headerSearchPath("../../vendor/dav1d/include"),
                .headerSearchPath("../../vendor/dav1d/src"),
                .unsafeFlags(["-ffast-math", "-fomit-frame-pointer", "-fno-align-functions"]),
            ]
        ),
        // libavif 1.4.2 (BSD-2-Clause), decoding through dav1d only.
        .target(
            name: "CAvif",
            dependencies: ["CDav1d"],
            path: "Sources/CAvif",
            cSettings: vendoredFlags + [
                .define("AVIF_CODEC_DAV1D", to: "1"),
                .headerSearchPath("../../vendor/libavif/include"),
                .headerSearchPath("../../vendor/libavif/third_party/libyuv/include"),
                .headerSearchPath("../../vendor/dav1d/include"),
            ]
        ),
        // libde265 1.1.3 (LGPL-3.0-or-later): HEVC.
        .target(
            name: "CDe265",
            path: "Sources/CDe265",
            cxxSettings: vendoredCxxFlags + [
                .define("HAVE_CONFIG_H"),
                .define("LIBDE265_STATIC_BUILD"),
                .headerSearchPath("config"),
                .headerSearchPath("../../vendor/libde265"),
                .headerSearchPath("../../vendor/libde265/libde265"),
            ]
        ),
        // libheif 1.23.7 (LGPL-3.0-or-later): HEIF containers, with its built-in
        // libde265 plugin and no other codec; plugin loading is off.
        .target(
            name: "CHeif",
            dependencies: ["CDe265"],
            path: "Sources/CHeif",
            cxxSettings: vendoredCxxFlags + [
                .define("ENABLE_MULTITHREADING_SUPPORT", to: "1"),
                .define("ENABLE_PARALLEL_TILE_DECODING", to: "1"),
                .define("HAVE_LIBDE265", to: "1"),
                .define("HAVE_UNISTD_H"),
                .define("HAVE_BIT"),
                .define("IS_BIG_ENDIAN", to: "0"),
                .define("LIBHEIF_STATIC_BUILD"),
                .define("LIBDE265_STATIC_BUILD"),
                .headerSearchPath("config"),
                .headerSearchPath("../../vendor/libheif/libheif"),
                .headerSearchPath("../../vendor/libheif/libheif/api"),
                .headerSearchPath("../../vendor/libde265"),
                .headerSearchPath("../CDe265/config"),
            ]
        ),
        // openh264 2.7.0 (BSD-2-Clause): the H.264 decoder and its arm64 assembly.
        .target(
            name: "COpenH264",
            path: "Sources/COpenH264",
            cSettings: vendoredFlags + [
                .define("HAVE_NEON_AARCH64"),
                .headerSearchPath("../../vendor/openh264/codec/common/arm64"),
            ],
            cxxSettings: vendoredCxxFlags + [
                .define("HAVE_NEON_AARCH64"),
                .headerSearchPath("../../vendor/openh264/codec/api/wels"),
                .headerSearchPath("../../vendor/openh264/codec/common/inc"),
                .headerSearchPath("../../vendor/openh264/codec/decoder/core/inc"),
                .headerSearchPath("../../vendor/openh264/codec/decoder/plus/inc"),
            ]
        ),
        // The decode entry points the helper calls: still images to RGBA and
        // video samples to 8-bit BGRA frames.
        .target(
            name: "DarkbloomMediaCodecs",
            dependencies: ["CDav1d", "CAvif", "CDe265", "CHeif", "COpenH264"],
            path: "Sources/DarkbloomMediaCodecs",
            cSettings: [
                .headerSearchPath("../../vendor/dav1d/include"),
                .headerSearchPath("../../vendor/libavif/include"),
                .headerSearchPath("../../vendor/libde265"),
                .headerSearchPath("../CDe265/config"),
                .headerSearchPath("../../vendor/libheif/libheif/api"),
                .headerSearchPath("../CHeif/config"),
                .headerSearchPath("../../vendor/openh264/codec/api"),
                .define("LIBHEIF_STATIC_BUILD"),
                .define("LIBDE265_STATIC_BUILD"),
            ],
            linkerSettings: [.linkedLibrary("c++")]
        ),
        // The provider/helper wire format. Foundation only.
        .target(
            name: "DarkbloomMediaDecoderProtocol",
            path: "Sources/DarkbloomMediaDecoderProtocol"
        ),
        // sandbox_init and sandbox_check, looked up at run time.
        .target(
            name: "CMediaDecoderSandbox",
            path: "Sources/CMediaDecoderSandbox"
        ),
        // The helper's request handling and process setup over the codecs; its
        // executable (provider-swift) is only the entry point.
        .target(
            name: "DarkbloomMediaDecoderService",
            dependencies: ["DarkbloomMediaCodecs", "DarkbloomMediaDecoderProtocol", "CMediaDecoderSandbox"],
            path: "Sources/DarkbloomMediaDecoderService"
        ),
        .testTarget(
            name: "DarkbloomMediaCodecsTests",
            dependencies: ["DarkbloomMediaCodecs", "DarkbloomMediaDecoderProtocol", "DarkbloomMediaDecoderService"],
            path: "Tests/DarkbloomMediaCodecsTests",
            resources: [.copy("Fixtures")]
        ),
    ],
    cLanguageStandard: .gnu11,
    cxxLanguageStandard: .cxx20
)
