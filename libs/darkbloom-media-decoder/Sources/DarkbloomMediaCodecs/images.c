// Copyright © 2026 Eigen Labs.
#include "DarkbloomMediaCodecs.h"

#include <avif/avif.h>
#include <dav1d/dav1d.h>
#include <libheif/heif.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

void dmd_image_free(dmd_image *image) {
    if (!image) return;
    free(image->pixels);
    free(image->icc);
    memset(image, 0, sizeof(*image));
}

static dmd_status copy_icc(const uint8_t *bytes, size_t size, dmd_image *out) {
    if (size == 0) return DMD_OK;
    out->icc = malloc(size);
    if (!out->icc) return DMD_ERROR_MEMORY;
    memcpy(out->icc, bytes, size);
    out->icc_size = size;
    return DMD_OK;
}

static int within_pixels(uint64_t width, uint64_t height, uint64_t max_pixels) {
    return width > 0 && height > 0 && width <= UINT32_MAX && height <= UINT32_MAX && width * height <= max_pixels;
}

// MARK: - HEIF

static dmd_status heif_status(struct heif_error error) {
    switch (error.code) {
    case heif_error_Ok: return DMD_OK;
    case heif_error_Memory_allocation_error: return DMD_ERROR_MEMORY;
    case heif_error_Unsupported_feature:
    case heif_error_Unsupported_filetype: return DMD_ERROR_UNSUPPORTED;
    default:
        return error.subcode == heif_suberror_Security_limit_exceeded ? DMD_ERROR_LIMIT : DMD_ERROR_INVALID;
    }
}

static pthread_once_t heif_initialized = PTHREAD_ONCE_INIT;

static void start_heif(void) {
    heif_init(NULL);
}

void dmd_prepare(void) {
    pthread_once(&heif_initialized, start_heif);
    // dav1d detects CPU features once, at the first decoder it opens.
    Dav1dSettings settings;
    dav1d_default_settings(&settings);
    settings.n_threads = 1;
    Dav1dContext *context = NULL;
    if (dav1d_open(&context, &settings) == 0) dav1d_close(&context);
}

dmd_status dmd_decode_heif(const uint8_t *data, size_t size, uint64_t max_pixels, int threads, dmd_image *out) {
    memset(out, 0, sizeof(*out));
    // libheif initializes itself on first use without a lock; once, up front.
    pthread_once(&heif_initialized, start_heif);
    struct heif_context *context = heif_context_alloc();
    if (!context) return DMD_ERROR_MEMORY;
    heif_security_limits *limits = heif_context_get_security_limits(context);
    if (limits && limits->max_image_size_pixels > max_pixels) limits->max_image_size_pixels = max_pixels;
    heif_context_set_max_decoding_threads(context, threads > 0 ? threads : 1);

    struct heif_image_handle *handle = NULL;
    struct heif_image *image = NULL;
    struct heif_decoding_options *options = NULL;
    dmd_status status = heif_status(heif_context_read_from_memory_without_copy(context, data, size, NULL));
    if (status == DMD_OK) status = heif_status(heif_context_get_primary_image_handle(context, &handle));
    if (status == DMD_OK
        && !within_pixels((uint64_t)heif_image_handle_get_width(handle),
                          (uint64_t)heif_image_handle_get_height(handle), max_pixels)) {
        status = DMD_ERROR_LIMIT;
    }
    if (status == DMD_OK) {
        options = heif_decoding_options_alloc();
        if (!options) status = DMD_ERROR_MEMORY;
    }
    const int alpha = status == DMD_OK && heif_image_handle_has_alpha_channel(handle);
    if (status == DMD_OK) {
        // Rotation, mirroring and crop applied; HDR reduced to 8 bits without a
        // tone curve; the RGB values stay in the file's own color space, which
        // the ICC profile or CICP below names (no conversion to sRGB).
        options->ignore_transformations = 0;
        options->convert_hdr_to_8bit = 1;
        options->output_image_nclx_profile_passthrough = 1;
        options->num_codec_threads = threads > 0 ? threads : 1;
        status = heif_status(heif_decode_image(handle, &image, heif_colorspace_RGB,
                                               alpha ? heif_chroma_interleaved_RGBA : heif_chroma_interleaved_RGB,
                                               options));
    }
    if (status == DMD_OK) {
        size_t stride = 0;
        const uint8_t *plane = heif_image_get_plane_readonly2(image, heif_channel_interleaved, &stride);
        const int width = heif_image_get_width(image, heif_channel_interleaved);
        const int height = heif_image_get_height(image, heif_channel_interleaved);
        const size_t channels = alpha ? 4 : 3;
        if (!plane || width <= 0 || height <= 0 || stride < channels * (size_t)width
            || !within_pixels((uint64_t)width, (uint64_t)height, max_pixels)) {
            status = DMD_ERROR_INVALID;
        } else {
            out->width = (uint32_t)width;
            out->height = (uint32_t)height;
            out->bytes_per_row = 4 * (size_t)width;
            out->has_alpha = (uint8_t)alpha;
            out->pixels = malloc(out->bytes_per_row * (size_t)height);
            if (!out->pixels) status = DMD_ERROR_MEMORY;
            for (int y = 0; status == DMD_OK && y < height; y++) {
                const uint8_t *source = plane + (size_t)y * stride;
                uint8_t *row = out->pixels + (size_t)y * out->bytes_per_row;
                if (alpha) {
                    memcpy(row, source, 4 * (size_t)width);
                } else {
                    for (int x = 0; x < width; x++) {
                        row[4 * x] = source[3 * x];
                        row[4 * x + 1] = source[3 * x + 1];
                        row[4 * x + 2] = source[3 * x + 2];
                        row[4 * x + 3] = 255;
                    }
                }
            }
        }
    }
    if (status == DMD_OK) {
        const heif_color_profile_type profile = heif_image_handle_get_color_profile_type(handle);
        if (profile == heif_color_profile_type_prof || profile == heif_color_profile_type_rICC) {
            const size_t icc_size = heif_image_handle_get_raw_color_profile_size(handle);
            uint8_t *icc = icc_size ? malloc(icc_size) : NULL;
            if (icc_size && !icc) {
                status = DMD_ERROR_MEMORY;
            } else if (icc && heif_image_handle_get_raw_color_profile(handle, icc).code == heif_error_Ok) {
                out->icc = icc;
                out->icc_size = icc_size;
                icc = NULL;
            }
            free(icc);
        }
        heif_color_profile_nclx *nclx = NULL;
        if (status == DMD_OK && heif_image_handle_get_nclx_color_profile(handle, &nclx).code == heif_error_Ok && nclx) {
            out->has_cicp = 1;
            out->cicp = (dmd_cicp){(uint16_t)nclx->color_primaries, (uint16_t)nclx->transfer_characteristics,
                                   (uint16_t)nclx->matrix_coefficients, nclx->full_range_flag};
            heif_nclx_color_profile_free(nclx);
        }
    }
    if (status != DMD_OK) dmd_image_free(out);
    heif_image_release(image);
    heif_decoding_options_free(options);
    heif_image_handle_release(handle);
    heif_context_free(context);
    return status;
}

// MARK: - AVIF

static dmd_status avif_status(avifResult result) {
    switch (result) {
    case AVIF_RESULT_OK: return DMD_OK;
    case AVIF_RESULT_OUT_OF_MEMORY: return DMD_ERROR_MEMORY;
    case AVIF_RESULT_NOT_IMPLEMENTED:
    case AVIF_RESULT_NO_CODEC_AVAILABLE: return DMD_ERROR_UNSUPPORTED;
    default: return DMD_ERROR_INVALID;
    }
}

/// Applies an AVIF's clean aperture, rotation and mirror (ISO/IEC 23008-12
/// order: crop, then rotate, then mirror) to `rgba`, replacing it.
static dmd_status avif_transform(const avifImage *image, uint8_t **rgba, uint32_t *width, uint32_t *height) {
    uint32_t x0 = 0, y0 = 0, w = *width, h = *height;
    if (image->transformFlags & AVIF_TRANSFORM_CLAP) {
        avifCropRect rect;
        avifDiagnostics diagnostics;
        avifDiagnosticsClearError(&diagnostics);
        if (avifCropRectFromCleanApertureBox(&rect, &image->clap, image->width, image->height, &diagnostics)
            && rect.width > 0 && rect.height > 0) {
            x0 = rect.x; y0 = rect.y; w = rect.width; h = rect.height;
        }
    }
    const int angle = (image->transformFlags & AVIF_TRANSFORM_IROT) ? (image->irot.angle & 3) : 0;
    const int mirror = (image->transformFlags & AVIF_TRANSFORM_IMIR) ? (int)image->imir.axis + 1 : 0;
    if (x0 == 0 && y0 == 0 && w == *width && h == *height && angle == 0 && mirror == 0) return DMD_OK;

    // irot is anti-clockwise in 90-degree steps.
    const uint32_t out_width = (angle & 1) ? h : w, out_height = (angle & 1) ? w : h;
    uint8_t *result = malloc((size_t)out_width * out_height * 4);
    if (!result) return DMD_ERROR_MEMORY;
    const size_t source_row = (size_t)*width * 4;
    for (uint32_t oy = 0; oy < out_height; oy++) {
        for (uint32_t ox = 0; ox < out_width; ox++) {
            // Undo the mirror (axis 0: vertical axis, left-right flip; axis 1: top-bottom), then the rotation.
            uint32_t mx = ox, my = oy;
            if (mirror == 1) mx = out_width - 1 - ox;
            if (mirror == 2) my = out_height - 1 - oy;
            uint32_t sx, sy;
            switch (angle) {
            case 1: sx = w - 1 - my; sy = mx; break;
            case 2: sx = w - 1 - mx; sy = h - 1 - my; break;
            case 3: sx = my; sy = h - 1 - mx; break;
            default: sx = mx; sy = my; break;
            }
            memcpy(result + ((size_t)oy * out_width + ox) * 4, *rgba + (size_t)(y0 + sy) * source_row + (size_t)(x0 + sx) * 4, 4);
        }
    }
    free(*rgba);
    *rgba = result;
    *width = out_width;
    *height = out_height;
    return DMD_OK;
}

dmd_status dmd_decode_avif(const uint8_t *data, size_t size, uint64_t max_pixels, int threads, dmd_image *out) {
    memset(out, 0, sizeof(*out));
    avifDecoder *decoder = avifDecoderCreate();
    if (!decoder) return DMD_ERROR_MEMORY;
    decoder->codecChoice = AVIF_CODEC_CHOICE_DAV1D;
    decoder->maxThreads = threads > 0 ? threads : 1;
    // libavif's own limit bounds parsing; `max_pixels` is checked once the
    // parse knows the size, so a large image reports a limit, not a parse error.
    decoder->imageSizeLimit = AVIF_DEFAULT_IMAGE_SIZE_LIMIT;
    decoder->strictFlags = AVIF_STRICT_DISABLED;
    decoder->ignoreExif = AVIF_TRUE;
    decoder->ignoreXMP = AVIF_TRUE;

    avifRGBImage rgb;
    memset(&rgb, 0, sizeof(rgb));
    dmd_status status = avif_status(avifDecoderSetIOMemory(decoder, data, size));
    if (status == DMD_OK) status = avif_status(avifDecoderParse(decoder));
    if (status == DMD_OK && !within_pixels(decoder->image->width, decoder->image->height, max_pixels)) {
        status = DMD_ERROR_LIMIT;
    }
    if (status == DMD_OK) status = avif_status(avifDecoderNextImage(decoder));
    const avifImage *image = decoder->image;
    if (status == DMD_OK) {
        avifRGBImageSetDefaults(&rgb, image);
        rgb.format = AVIF_RGB_FORMAT_RGBA;
        rgb.depth = 8;
        rgb.alphaPremultiplied = AVIF_FALSE;
        rgb.maxThreads = threads > 0 ? threads : 1;
        status = avif_status(avifRGBImageAllocatePixels(&rgb));
    }
    if (status == DMD_OK) status = avif_status(avifImageYUVToRGB(image, &rgb));
    if (status == DMD_OK) {
        uint32_t width = rgb.width, height = rgb.height;
        uint8_t *pixels = malloc((size_t)width * height * 4);
        if (!pixels) status = DMD_ERROR_MEMORY;
        for (uint32_t y = 0; status == DMD_OK && y < height; y++) {
            memcpy(pixels + (size_t)y * width * 4, rgb.pixels + (size_t)y * rgb.rowBytes, (size_t)width * 4);
        }
        if (status == DMD_OK) status = avif_transform(image, &pixels, &width, &height);
        if (status == DMD_OK) {
            out->pixels = pixels;
            out->width = width;
            out->height = height;
            out->bytes_per_row = (size_t)width * 4;
            out->has_alpha = image->alphaPlane != NULL;
        } else {
            free(pixels);
        }
    }
    if (status == DMD_OK) status = copy_icc(image->icc.data, image->icc.size, out);
    if (status == DMD_OK) {
        out->has_cicp = 1;
        out->cicp = (dmd_cicp){image->colorPrimaries, image->transferCharacteristics, image->matrixCoefficients,
                               image->yuvRange == AVIF_RANGE_FULL};
    }
    if (status != DMD_OK) dmd_image_free(out);
    avifRGBImageFreePixels(&rgb);
    avifDecoderDestroy(decoder);
    return status;
}
