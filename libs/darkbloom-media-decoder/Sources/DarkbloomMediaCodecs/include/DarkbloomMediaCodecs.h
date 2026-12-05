// Copyright © 2026 Eigen Labs.
#ifndef DARKBLOOM_MEDIA_CODECS_H
#define DARKBLOOM_MEDIA_CODECS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// One-time library setup that reads system state (dav1d's CPU feature
/// detection, libheif's initialization). The helper calls it before it
/// enters its sandbox.
void dmd_prepare(void);

/// Fixed failure kinds. They never carry request content.
typedef enum {
    DMD_OK = 0,
    /// The bytes are not a decodable file of the requested kind.
    DMD_ERROR_INVALID = 1,
    /// The media exceeds a limit the caller set (pixels, frames).
    DMD_ERROR_LIMIT = 2,
    /// The file uses a feature these decoders do not support.
    DMD_ERROR_UNSUPPORTED = 3,
    /// Allocation failed.
    DMD_ERROR_MEMORY = 4,
} dmd_status;

/// Coding-independent code points (ITU-T H.273) of a still image without an
/// ICC profile.
typedef struct {
    uint16_t color_primaries;
    uint16_t transfer_characteristics;
    uint16_t matrix_coefficients;
    uint8_t full_range;
} dmd_cicp;

/// A decoded still image: 8-bit RGBA rows, alpha not premultiplied, with the
/// file's rotation, mirroring and crop applied. `icc` (when present) or `cicp`
/// says what the RGB values mean; they are not converted to another space.
typedef struct {
    uint32_t width;
    uint32_t height;
    size_t bytes_per_row;
    uint8_t *pixels;
    uint8_t has_alpha;
    uint8_t *icc;
    size_t icc_size;
    uint8_t has_cicp;
    dmd_cicp cicp;
} dmd_image;

/// Decodes the primary image of a HEIF file whose HEVC-coded image items
/// (HEIC) libheif reads. Refuses an image over `max_pixels` before decoding it.
dmd_status dmd_decode_heif(const uint8_t *data, size_t size, uint64_t max_pixels, int threads, dmd_image *out);

/// Decodes the first image of an AVIF file (libavif with dav1d).
dmd_status dmd_decode_avif(const uint8_t *data, size_t size, uint64_t max_pixels, int threads, dmd_image *out);

void dmd_image_free(dmd_image *image);

typedef enum {
    DMD_CODEC_H264 = 1,
    DMD_CODEC_HEVC = 2,
    DMD_CODEC_AV1 = 3,
} dmd_codec;

/// The YCbCr-to-RGB conversion of a video track, as its container or
/// bitstream declares it.
typedef enum {
    DMD_MATRIX_BT601 = 1,
    DMD_MATRIX_BT709 = 2,
    DMD_MATRIX_BT2020 = 3,
    DMD_MATRIX_SMPTE240M = 4,
} dmd_matrix;

typedef struct dmd_video dmd_video;

/// Opens a decoder for one video track. `configuration` is the track's
/// decoder configuration record (avcC, hvcC or av1C). Every output frame must
/// be `width` x `height`; a frame of any other size fails the stream.
dmd_status dmd_video_open(dmd_codec codec, const uint8_t *configuration, size_t configuration_size,
                          uint32_t width, uint32_t height, dmd_matrix matrix, int full_range, int threads,
                          dmd_video **out);

/// Queues one coded sample (length-prefixed NAL units for H.264 and HEVC, OBUs
/// for AV1), in decode order, with its presentation timestamp. Timestamps are
/// unique. `later_pts_floor` is the earliest presentation timestamp, from the
/// skip point on (`dmd_video_skip_before`), of the samples still to be sent
/// (INT64_MAX when none), which says when a frame can go out in order.
dmd_status dmd_video_send(dmd_video *video, const uint8_t *sample, size_t size, int64_t pts, int64_t later_pts_floor);

/// Marks the end of the samples, so the decoder releases every frame it holds.
dmd_status dmd_video_finish(dmd_video *video);

/// Frames presenting before `pts` come out early and unconverted (`*bgra`
/// NULL), and samples presenting before it never hold later frames back:
/// seeking needs only the frames from `pts` on. Until the next reset.
void dmd_video_skip_before(dmd_video *video, int64_t pts);

/// The next decoded frame, in presentation order: `*bgra` is `width * 4 *
/// height` bytes owned by `video` and valid until the next call (NULL for a
/// skipped frame). Returns 1 for a frame, 0 when the decoder needs more
/// samples (or holds no more after `dmd_video_finish`), or a negative
/// `dmd_status`.
int dmd_video_receive(dmd_video *video, const uint8_t **bgra, int64_t *pts);

/// Drops every queued sample and frame, so decoding can restart at a sync sample.
void dmd_video_reset(dmd_video *video);

void dmd_video_close(dmd_video *video);

/// Converts one 8-to-16-bit planar YCbCr picture to 8-bit BGRA (alpha 255).
/// `chroma_shift_x`/`_y` are 1 for subsampled chroma; `bit_depth` 8 reads
/// bytes, more reads native-endian 16-bit samples. Exposed for tests.
void dmd_yuv_to_bgra(const uint8_t *const planes[3], const size_t strides[3], uint32_t width, uint32_t height,
                     int chroma_shift_x, int chroma_shift_y, int bit_depth, int monochrome, dmd_matrix matrix,
                     int full_range, uint8_t *bgra, size_t bgra_bytes_per_row);

#ifdef __cplusplus
}
#endif

#endif
