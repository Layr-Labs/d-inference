// Copyright © 2026 Eigen Labs.
#include "DarkbloomMediaCodecs.h"

#include <dav1d/dav1d.h>
#include <errno.h>
#include <libde265/de265.h>
#include <stdlib.h>
#include <string.h>
#include <wels/codec_api.h>

/// Decoded frames held for reordering, and samples sent whose frame has not
/// come out yet. Real streams reorder a few frames; more means a broken stream.
enum { FRAME_QUEUE_CAPACITY = 32, PENDING_CAPACITY = 64 };

typedef struct {
    uint8_t *bgra;
    int64_t pts;
} queued_frame;

struct dmd_video {
    dmd_codec codec;
    uint32_t width, height;
    dmd_matrix matrix;
    int full_range;
    // Parameter sets as Annex B (H.264) or NAL units (HEVC), replayed after a reset.
    uint8_t *parameter_sets;
    size_t parameter_sets_size;
    int nal_length_size;
    uint8_t *scratch;
    size_t scratch_capacity;
    // Sorted by presentation timestamp.
    queued_frame queue[FRAME_QUEUE_CAPACITY];
    int queue_count;
    int64_t pending[PENDING_CAPACITY];
    int pending_count;
    // The earliest presentation timestamp of the samples not yet sent.
    int64_t later_floor;
    // Frames presenting before this are released unconverted.
    int64_t skip_before;
    int finished;
    uint8_t *spare[FRAME_QUEUE_CAPACITY];
    int spare_count;
    uint8_t *current;
    ISVCDecoder *h264;
    de265_decoder_context *hevc;
    Dav1dContext *av1;
    int threads;
    int failed;
};

// MARK: - Byte helpers

static int read_be(const uint8_t *data, size_t size, size_t offset, int bytes, uint32_t *out) {
    if (offset > size || (size_t)bytes > size - offset) return 0;
    uint32_t value = 0;
    for (int i = 0; i < bytes; i++) value = (value << 8) | data[offset + (size_t)i];
    *out = value;
    return 1;
}

static int append(uint8_t **buffer, size_t *size, size_t *capacity, const uint8_t *bytes, size_t count) {
    if (count > SIZE_MAX - *size) return 0;
    if (*size + count > *capacity) {
        size_t grown = *capacity ? *capacity : 4096;
        while (grown < *size + count) {
            if (grown > SIZE_MAX / 2) return 0;
            grown *= 2;
        }
        uint8_t *resized = realloc(*buffer, grown);
        if (!resized) return 0;
        *buffer = resized;
        *capacity = grown;
    }
    memcpy(*buffer + *size, bytes, count);
    *size += count;
    return 1;
}

static const uint8_t start_code[4] = {0, 0, 0, 1};

// MARK: - Frame queue

static uint8_t *take_buffer(dmd_video *video) {
    if (video->spare_count > 0) return video->spare[--video->spare_count];
    return malloc((size_t)video->width * video->height * 4);
}

static void give_buffer(dmd_video *video, uint8_t *buffer) {
    if (!buffer) return;
    if (video->spare_count < FRAME_QUEUE_CAPACITY) {
        video->spare[video->spare_count++] = buffer;
    } else {
        free(buffer);
    }
}

/// The decoders' own limit on a coded picture, in pixels. An encoder may code
/// a picture larger than the track and crop it (an HEVC conformance window:
/// Apple's encoder codes 128 x 128 as 160 x 128, and anything under 160 x 64
/// at least that), so the limit leaves a margin; `enqueue` still refuses any
/// output of another size than the track's.
static uint32_t coded_pixel_limit(const dmd_video *video) {
    const uint64_t pixels = ((uint64_t)video->width + 256) * ((uint64_t)video->height + 256);
    return pixels > UINT32_MAX ? UINT32_MAX : (uint32_t)pixels;
}

/// Converts and queues one decoded picture. Refuses a picture whose size is not
/// the track's: the provider serves fixed-size frames.
static dmd_status enqueue(dmd_video *video, const uint8_t *const planes[3], const size_t strides[3], uint32_t width,
                          uint32_t height, int shift_x, int shift_y, int bit_depth, int monochrome, int64_t pts) {
    if (width != video->width || height != video->height) return DMD_ERROR_INVALID;
    if (bit_depth < 8 || bit_depth > 16) return DMD_ERROR_UNSUPPORTED;
    if (video->queue_count == FRAME_QUEUE_CAPACITY) return DMD_ERROR_LIMIT;
    uint8_t *bgra = NULL;
    if (pts >= video->skip_before) {
        bgra = take_buffer(video);
        if (!bgra) return DMD_ERROR_MEMORY;
        dmd_yuv_to_bgra(planes, strides, width, height, shift_x, shift_y, bit_depth, monochrome, video->matrix,
                        video->full_range, bgra, (size_t)width * 4);
    }
    for (int i = 0; i < video->pending_count; i++) {
        if (video->pending[i] == pts) {
            video->pending[i] = video->pending[--video->pending_count];
            break;
        }
    }
    int slot = video->queue_count;
    while (slot > 0 && video->queue[slot - 1].pts > pts) {
        video->queue[slot] = video->queue[slot - 1];
        slot--;
    }
    video->queue[slot] = (queued_frame){bgra, pts};
    video->queue_count++;
    return DMD_OK;
}

/// Whether the earliest queued frame may go out: no sample in the decoder or
/// still to be sent presents before it. Decoders release frames in their own
/// order (libde265 can release one before an earlier B-frame arrives), so the
/// order comes from the timestamps alone.
static int earliest_frame_ready(const dmd_video *video) {
    if (video->queue_count == 0) return 0;
    const int64_t pts = video->queue[0].pts;
    if (video->finished || pts < video->skip_before) return 1;
    if (video->later_floor < pts) return 0;
    for (int i = 0; i < video->pending_count; i++) {
        // A skipped frame never holds a wanted one back.
        if (video->pending[i] >= video->skip_before && video->pending[i] < pts) return 0;
    }
    return 1;
}

static void clear_queue(dmd_video *video) {
    for (int i = 0; i < video->queue_count; i++) give_buffer(video, video->queue[i].bgra);
    video->queue_count = 0;
    video->pending_count = 0;
    video->finished = 0;
    video->skip_before = INT64_MIN;
}

// MARK: - H.264 (openh264)

/// avcC (ISO/IEC 14496-15 5.3.3.1): NAL length size, then the SPS and PPS
/// arrays, kept as Annex B for the decoder.
static dmd_status parse_avcc(dmd_video *video, const uint8_t *data, size_t size) {
    uint32_t value;
    if (!read_be(data, size, 0, 1, &value) || value != 1 || !read_be(data, size, 4, 1, &value)) return DMD_ERROR_INVALID;
    video->nal_length_size = (int)(value & 3) + 1;
    size_t offset = 5, capacity = 0;
    for (int array = 0; array < 2; array++) {
        if (!read_be(data, size, offset, 1, &value)) return DMD_ERROR_INVALID;
        const uint32_t count = array == 0 ? (value & 0x1f) : value;
        offset += 1;
        for (uint32_t i = 0; i < count; i++) {
            uint32_t length;
            if (!read_be(data, size, offset, 2, &length) || length > size - offset - 2) return DMD_ERROR_INVALID;
            if (!append(&video->parameter_sets, &video->parameter_sets_size, &capacity, start_code, 4)
                || !append(&video->parameter_sets, &video->parameter_sets_size, &capacity, data + offset + 2, length)) {
                return DMD_ERROR_MEMORY;
            }
            offset += 2 + length;
        }
    }
    return video->parameter_sets_size ? DMD_OK : DMD_ERROR_INVALID;
}

static dmd_status h264_take(dmd_video *video, const SBufferInfo *info, unsigned char *const destination[3]) {
    if (info->iBufferStatus != 1) return DMD_OK;
    const uint8_t *planes[3] = {destination[0], destination[1], destination[2]};
    const size_t strides[3] = {(size_t)info->UsrData.sSystemBuffer.iStride[0],
                               (size_t)info->UsrData.sSystemBuffer.iStride[1],
                               (size_t)info->UsrData.sSystemBuffer.iStride[1]};
    if (!planes[0] || !planes[1] || !planes[2]) return DMD_ERROR_INVALID;
    return enqueue(video, planes, strides, (uint32_t)info->UsrData.sSystemBuffer.iWidth,
                   (uint32_t)info->UsrData.sSystemBuffer.iHeight, 1, 1, 8, 0, (int64_t)info->uiOutYuvTimeStamp);
}

static dmd_status h264_decode(dmd_video *video, const uint8_t *annex_b, size_t size, int64_t pts) {
    if (size > INT32_MAX) return DMD_ERROR_LIMIT;
    unsigned char *destination[3] = {NULL, NULL, NULL};
    SBufferInfo info;
    memset(&info, 0, sizeof(info));
    info.uiInBsTimeStamp = (unsigned long long)pts;
    const DECODING_STATE state = (*video->h264)->DecodeFrameNoDelay(video->h264, annex_b, (int)size, destination, &info);
    if (state != dsErrorFree && info.iBufferStatus != 1) return DMD_ERROR_INVALID;
    return h264_take(video, &info, destination);
}

static dmd_status h264_open(dmd_video *video) {
    // Single-threaded: openh264's threaded decoder (DECODER_OPTION_NUM_OF_THREADS)
    // is experimental and frees frame state its threads still write.
    if (WelsCreateDecoder(&video->h264) != 0 || !video->h264) return DMD_ERROR_MEMORY;
    SDecodingParam parameters;
    memset(&parameters, 0, sizeof(parameters));
    parameters.sVideoProperty.eVideoBsType = VIDEO_BITSTREAM_AVC;
    parameters.eEcActiveIdc = ERROR_CON_DISABLE;
    if ((*video->h264)->Initialize(video->h264, &parameters) != 0) return DMD_ERROR_INVALID;
    return h264_decode(video, video->parameter_sets, video->parameter_sets_size, 0);
}

static dmd_status h264_finish(dmd_video *video) {
    int end = 1;
    (*video->h264)->SetOption(video->h264, DECODER_OPTION_END_OF_STREAM, &end);
    for (int i = 0; i < FRAME_QUEUE_CAPACITY; i++) {
        unsigned char *destination[3] = {NULL, NULL, NULL};
        SBufferInfo info;
        memset(&info, 0, sizeof(info));
        (*video->h264)->FlushFrame(video->h264, destination, &info);
        if (info.iBufferStatus != 1) return DMD_OK;
        const dmd_status status = h264_take(video, &info, destination);
        if (status != DMD_OK) return status;
    }
    return DMD_ERROR_LIMIT;
}

static void h264_close(dmd_video *video) {
    if (!video->h264) return;
    (*video->h264)->Uninitialize(video->h264);
    WelsDestroyDecoder(video->h264);
    video->h264 = NULL;
}

// MARK: - HEVC (libde265)

/// hvcC (ISO/IEC 14496-15 8.3.3.1): NAL length size, then arrays of VPS, SPS,
/// PPS and SEI NAL units.
static dmd_status parse_hvcc(dmd_video *video, const uint8_t *data, size_t size) {
    uint32_t value, arrays;
    if (!read_be(data, size, 0, 1, &value) || value != 1 || !read_be(data, size, 21, 1, &value)
        || !read_be(data, size, 22, 1, &arrays)) {
        return DMD_ERROR_INVALID;
    }
    video->nal_length_size = (int)(value & 3) + 1;
    size_t offset = 23, capacity = 0;
    for (uint32_t array = 0; array < arrays; array++) {
        uint32_t count;
        if (!read_be(data, size, offset + 1, 2, &count)) return DMD_ERROR_INVALID;
        offset += 3;
        for (uint32_t i = 0; i < count; i++) {
            uint32_t length;
            if (!read_be(data, size, offset, 2, &length) || length > size - offset - 2) return DMD_ERROR_INVALID;
            // Stored length-prefixed (4 bytes) for de265_push_NAL.
            const uint8_t prefix[4] = {(uint8_t)(length >> 24), (uint8_t)(length >> 16), (uint8_t)(length >> 8),
                                       (uint8_t)length};
            if (!append(&video->parameter_sets, &video->parameter_sets_size, &capacity, prefix, 4)
                || !append(&video->parameter_sets, &video->parameter_sets_size, &capacity, data + offset + 2, length)) {
                return DMD_ERROR_MEMORY;
            }
            offset += 2 + length;
        }
    }
    return video->parameter_sets_size ? DMD_OK : DMD_ERROR_INVALID;
}

static dmd_status hevc_push(dmd_video *video, const uint8_t *data, size_t size, int length_size, int64_t pts) {
    size_t offset = 0;
    while (offset < size) {
        uint32_t length;
        if (!read_be(data, size, offset, length_size, &length) || length > size - offset - (size_t)length_size) {
            return DMD_ERROR_INVALID;
        }
        offset += (size_t)length_size;
        if (length > 0 && de265_push_NAL(video->hevc, data + offset, (int)length, pts, NULL) != DE265_OK) {
            return DMD_ERROR_INVALID;
        }
        offset += length;
    }
    return DMD_OK;
}

static dmd_status hevc_drain(dmd_video *video) {
    for (;;) {
        int more = 0;
        const de265_error error = de265_decode(video->hevc, &more);
        const de265_image *image;
        while ((image = de265_get_next_picture(video->hevc)) != NULL) {
            const de265_chroma chroma = de265_get_chroma_format(image);
            int strides[3] = {0, 0, 0};
            const uint8_t *planes[3];
            for (int c = 0; c < 3; c++) planes[c] = de265_get_image_plane(image, chroma == de265_chroma_mono ? 0 : c, &strides[c]);
            const size_t sizes[3] = {(size_t)strides[0], (size_t)strides[1], (size_t)strides[2]};
            const dmd_status status = enqueue(
                video, planes, sizes, (uint32_t)de265_get_image_width(image, 0), (uint32_t)de265_get_image_height(image, 0),
                chroma == de265_chroma_420 || chroma == de265_chroma_422, chroma == de265_chroma_420,
                de265_get_bits_per_pixel(image, 0), chroma == de265_chroma_mono, de265_get_image_PTS(image));
            de265_release_next_picture(video->hevc);
            if (status != DMD_OK) return status;
        }
        if (error == DE265_ERROR_WAITING_FOR_INPUT_DATA || !more) return DMD_OK;
        if (!de265_isOK(error)) return DMD_ERROR_INVALID;
    }
}

static dmd_status hevc_open(dmd_video *video) {
    video->hevc = de265_new_decoder();
    if (!video->hevc) return DMD_ERROR_MEMORY;
    de265_security_limits *limits = de265_get_security_limits(video->hevc);
    if (limits) limits->max_image_size_pixels = coded_pixel_limit(video);
    de265_set_parameter_bool(video->hevc, DE265_DECODER_PARAM_SUPPRESS_FAULTY_PICTURES, 1);
    if (video->threads > 1) de265_start_worker_threads(video->hevc, video->threads);
    return hevc_push(video, video->parameter_sets, video->parameter_sets_size, 4, 0);
}

static void hevc_close(dmd_video *video) {
    if (!video->hevc) return;
    de265_free_decoder(video->hevc);
    video->hevc = NULL;
}

// MARK: - AV1 (dav1d)

static dmd_status av1_take(dmd_video *video) {
    for (;;) {
        Dav1dPicture picture;
        memset(&picture, 0, sizeof(picture));
        const int result = dav1d_get_picture(video->av1, &picture);
        if (result == DAV1D_ERR(EAGAIN)) return DMD_OK;
        if (result < 0) return DMD_ERROR_INVALID;
        const int layout = picture.p.layout;
        const uint8_t *planes[3] = {picture.data[0], picture.data[1], picture.data[2]};
        const size_t strides[3] = {(size_t)picture.stride[0], (size_t)picture.stride[1], (size_t)picture.stride[1]};
        const dmd_status status = enqueue(
            video, planes, strides, (uint32_t)picture.p.w, (uint32_t)picture.p.h,
            layout == DAV1D_PIXEL_LAYOUT_I420 || layout == DAV1D_PIXEL_LAYOUT_I422, layout == DAV1D_PIXEL_LAYOUT_I420,
            picture.p.bpc, layout == DAV1D_PIXEL_LAYOUT_I400, picture.m.timestamp);
        dav1d_picture_unref(&picture);
        if (status != DMD_OK) return status;
    }
}

static dmd_status av1_open(dmd_video *video, const uint8_t *configuration, size_t size) {
    // av1C (AV1-ISOBMFF 2.3): marker/version 0x81, then optional configOBUs,
    // which the first key frame repeats.
    if (size < 4 || configuration[0] != 0x81) return DMD_ERROR_INVALID;
    Dav1dSettings settings;
    dav1d_default_settings(&settings);
    settings.n_threads = video->threads;
    settings.max_frame_delay = 1;
    settings.frame_size_limit = coded_pixel_limit(video);
    settings.all_layers = 0;
    settings.logger.callback = NULL;
    return dav1d_open(&video->av1, &settings) == 0 ? DMD_OK : DMD_ERROR_MEMORY;
}

static dmd_status av1_send(dmd_video *video, const uint8_t *sample, size_t size, int64_t pts) {
    Dav1dData data;
    memset(&data, 0, sizeof(data));
    uint8_t *buffer = dav1d_data_create(&data, size);
    if (!buffer) return DMD_ERROR_MEMORY;
    memcpy(buffer, sample, size);
    data.m.timestamp = pts;
    while (data.sz > 0) {
        const int result = dav1d_send_data(video->av1, &data);
        if (result == DAV1D_ERR(EAGAIN)) {
            const dmd_status status = av1_take(video);
            if (status != DMD_OK) {
                dav1d_data_unref(&data);
                return status;
            }
            continue;
        }
        if (result < 0) {
            dav1d_data_unref(&data);
            return DMD_ERROR_INVALID;
        }
    }
    return av1_take(video);
}

// MARK: - Public entry points

dmd_status dmd_video_open(dmd_codec codec, const uint8_t *configuration, size_t configuration_size,
                          uint32_t width, uint32_t height, dmd_matrix matrix, int full_range, int threads,
                          dmd_video **out) {
    *out = NULL;
    if (width == 0 || height == 0 || (uint64_t)width * height > (1u << 28)) return DMD_ERROR_LIMIT;
    dmd_video *video = calloc(1, sizeof(*video));
    if (!video) return DMD_ERROR_MEMORY;
    video->codec = codec;
    video->width = width;
    video->height = height;
    video->matrix = matrix;
    video->full_range = full_range;
    video->threads = threads > 0 ? threads : 1;
    video->later_floor = INT64_MAX;
    video->skip_before = INT64_MIN;
    dmd_status status;
    switch (codec) {
    case DMD_CODEC_H264:
        status = parse_avcc(video, configuration, configuration_size);
        if (status == DMD_OK) status = h264_open(video);
        break;
    case DMD_CODEC_HEVC:
        status = parse_hvcc(video, configuration, configuration_size);
        if (status == DMD_OK) status = hevc_open(video);
        break;
    case DMD_CODEC_AV1:
        status = av1_open(video, configuration, configuration_size);
        break;
    default:
        status = DMD_ERROR_UNSUPPORTED;
    }
    if (status != DMD_OK) {
        dmd_video_close(video);
        return status;
    }
    *out = video;
    return DMD_OK;
}

dmd_status dmd_video_send(dmd_video *video, const uint8_t *sample, size_t size, int64_t pts, int64_t later_pts_floor) {
    if (video->failed || video->finished) return DMD_ERROR_INVALID;
    if (video->pending_count == PENDING_CAPACITY) {
        video->failed = 1;
        return DMD_ERROR_LIMIT;
    }
    video->pending[video->pending_count++] = pts;
    video->later_floor = later_pts_floor;
    dmd_status status = DMD_OK;
    switch (video->codec) {
    case DMD_CODEC_H264: {
        // Length-prefixed NAL units to Annex B.
        size_t offset = 0, used = 0;
        while (status == DMD_OK && offset < size) {
            uint32_t length;
            if (!read_be(sample, size, offset, video->nal_length_size, &length)
                || length > size - offset - (size_t)video->nal_length_size) {
                status = DMD_ERROR_INVALID;
                break;
            }
            offset += (size_t)video->nal_length_size;
            if (!append(&video->scratch, &used, &video->scratch_capacity, start_code, 4)
                || !append(&video->scratch, &used, &video->scratch_capacity, sample + offset, length)) {
                status = DMD_ERROR_MEMORY;
            }
            offset += length;
        }
        if (status == DMD_OK && used > 0) status = h264_decode(video, video->scratch, used, pts);
        break;
    }
    case DMD_CODEC_HEVC:
        status = hevc_push(video, sample, size, video->nal_length_size, pts);
        if (status == DMD_OK) {
            de265_push_end_of_frame(video->hevc);
            status = hevc_drain(video);
        }
        break;
    case DMD_CODEC_AV1:
        status = av1_send(video, sample, size, pts);
        break;
    }
    if (status != DMD_OK) video->failed = 1;
    return status;
}

dmd_status dmd_video_finish(dmd_video *video) {
    if (video->failed) return DMD_ERROR_INVALID;
    dmd_status status = DMD_OK;
    switch (video->codec) {
    case DMD_CODEC_H264: status = h264_finish(video); break;
    case DMD_CODEC_HEVC:
        status = de265_flush_data(video->hevc) == DE265_OK ? hevc_drain(video) : DMD_ERROR_INVALID;
        break;
    case DMD_CODEC_AV1: status = av1_take(video); break;
    }
    // Samples that produced no frame (none should) no longer hold frames back.
    video->finished = 1;
    if (status != DMD_OK) video->failed = 1;
    return status;
}

void dmd_video_skip_before(dmd_video *video, int64_t pts) {
    video->skip_before = pts;
}

int dmd_video_receive(dmd_video *video, const uint8_t **bgra, int64_t *pts) {
    give_buffer(video, video->current);
    video->current = NULL;
    if (video->failed) return -DMD_ERROR_INVALID;
    if (!earliest_frame_ready(video)) return 0;
    const queued_frame frame = video->queue[0];
    video->queue_count--;
    memmove(video->queue, video->queue + 1, (size_t)video->queue_count * sizeof(queued_frame));
    video->current = frame.bgra;
    *bgra = frame.bgra;
    *pts = frame.pts;
    return 1;
}

void dmd_video_reset(dmd_video *video) {
    clear_queue(video);
    give_buffer(video, video->current);
    video->current = NULL;
    video->failed = 0;
    switch (video->codec) {
    case DMD_CODEC_H264:
        h264_close(video);
        if (h264_open(video) != DMD_OK) video->failed = 1;
        clear_queue(video);
        break;
    case DMD_CODEC_HEVC:
        de265_reset(video->hevc);
        if (hevc_push(video, video->parameter_sets, video->parameter_sets_size, 4, 0) != DMD_OK) video->failed = 1;
        break;
    case DMD_CODEC_AV1:
        dav1d_flush(video->av1);
        break;
    }
}

void dmd_video_close(dmd_video *video) {
    if (!video) return;
    h264_close(video);
    hevc_close(video);
    if (video->av1) dav1d_close(&video->av1);
    clear_queue(video);
    give_buffer(video, video->current);
    for (int i = 0; i < video->spare_count; i++) free(video->spare[i]);
    free(video->parameter_sets);
    free(video->scratch);
    free(video);
}
