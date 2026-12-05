# Darkbloom isolated media decoder

The decoders behind `darkbloom-media-decoder`, the sandboxed helper the
provider spawns to decode HEIC/HEIF and AVIF stills and H.264, HEVC and AV1
video. Through ImageIO or AVFoundation those formats decode in VideoToolbox's
decoder service, which a process reaches through the bootstrap port its
launcher chose (`docs/threat-model.yaml`, T-063). The helper decodes them with
bundled software decoders instead and reaches no service (T-072). The
executable itself is `provider-swift/Sources/DarkbloomMediaDecoderHelper`; the
provider's side is
`provider-swift/Sources/ProviderCore/Inference/Vision/IsolatedMedia/`.

| Module | Responsibility |
| --- | --- |
| `DarkbloomMediaCodecs` | C glue over the decoders: one still to straight RGBA, with its orientation applied (`images.c`); a video track's coded samples to BGRA frames in presentation order (`video.c`); YCbCr to BGRA for the declared matrix and range (`yuv_to_bgra.c`). Every size, count and allocation is bounded. |
| `CDav1d`, `CAvif`, `CDe265`, `CHeif`, `COpenH264` | The vendored decoders, compiled from the `vendor/` submodules through generated wrappers (`scripts/generate-wrappers.py`) with fixed configuration headers. |
| `DarkbloomMediaDecoderProtocol` | Length-prefixed messages between the provider and the helper, strictly decoded on both sides, over the socket the helper inherits on descriptor 3. |
| `DarkbloomMediaDecoderService` | The helper's serve loop (`MediaDecoderService`, `VideoDecodeSession`) and process setup (`MediaDecoderProcess`): it enters its deny-everything sandbox (`(deny default)`), checks the sandbox's answers, then serves one image or one video and exits. |
| `CMediaDecoderSandbox` | Enters the sandbox and asks the sandbox about the process's own policy. |

The helper runs one request's media: the provider spawns one per image and per
video, kills it past its memory budget or reply deadline, and treats a malformed
reply as a failed decode. A video helper decodes frames on demand by
presentation index, from the nearest sync sample before it.

## Tests

`swift test --package-path libs/darkbloom-media-decoder` reads the synthetic
fixtures in `Tests/DarkbloomMediaCodecsTests/Fixtures` (made by
`scripts/fixtures/`) against fixed expected colors, orientation, alpha, frame
order and limits, and encodes a small HEVC movie with Apple's encoder to check
a cropped coded picture. `IsolatedMediaDecodeTests` in `provider-swift` runs
the built helper end to end (`docs/developer/test.md`).

## Vendored decoders and licenses

| Decoder | Version | License | Decodes |
| --- | --- | --- | --- |
| [dav1d](https://code.videolan.org/videolan/dav1d) | 1.5.5 | BSD-2-Clause | AV1 video, and AVIF through libavif |
| [libavif](https://github.com/AOMediaCodec/libavif) | 1.4.2 | BSD-2-Clause | AVIF containers |
| [libde265](https://github.com/strukturag/libde265) | 1.1.3 | LGPL-3.0-or-later | HEVC video, and HEIC through libheif |
| [libheif](https://github.com/strukturag/libheif) | 1.23.7 | LGPL-3.0-or-later | HEIF containers |
| [openh264](https://github.com/cisco/openh264) | 2.7.0 | BSD-2-Clause | H.264 video |

All five are linked statically into the helper, which the release signs with a
parent launch constraint (`scripts/sign-media-decoder.sh`).

### Open for a maintainer decision

These questions are recorded, not decided:

- **LGPL relinking.** libde265 and libheif are LGPL-3.0-or-later. The license
  lets a recipient run the work with a modified library: by dynamic linking or
  with the object files to relink, and with installation information for a
  consumer product. A relinked helper would carry no Darkbloom signature, so
  the provider and the launch constraint refuse to start it. Options include
  shipping the object files and instructions, linking the two libraries
  dynamically, or replacing them.
- **Notices.** The BSD-2-Clause and LGPL licenses require their notices with a
  binary distribution. The app does not carry them yet.
- **Patents.** HEVC and H.264 are covered by patent pools. openh264 built from
  source carries no patent license from Cisco, whose coverage applies only to
  its own distributed binaries. AV1 is royalty-free under the AOMedia patent
  license, while a third-party pool asserts AV1 patents.
- **Sources.** The submodules point at the upstream repositories. Whether to
  mirror them under Layr-Labs, as the MLX dependencies are, is open.
