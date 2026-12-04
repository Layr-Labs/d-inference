// Copyright © 2026 Eigen Labs.
#include "DarkbloomMediaCodecs.h"

#include <math.h>

// Kr and Kb of each matrix (ITU-T H.273 MatrixCoefficients 1, 5/6, 9 and 7).
static void matrix_weights(dmd_matrix matrix, double *kr, double *kb) {
    switch (matrix) {
    case DMD_MATRIX_BT601: *kr = 0.299; *kb = 0.114; return;
    case DMD_MATRIX_BT2020: *kr = 0.2627; *kb = 0.0593; return;
    case DMD_MATRIX_SMPTE240M: *kr = 0.212; *kb = 0.087; return;
    case DMD_MATRIX_BT709:
    default: *kr = 0.2126; *kb = 0.0722; return;
    }
}

static inline uint8_t clamp_byte(int32_t value) {
    return value < 0 ? 0 : value > 255 ? 255 : (uint8_t)value;
}

static inline int32_t sample(const uint8_t *row, uint32_t x, int bit_depth) {
    return bit_depth > 8 ? ((const uint16_t *)row)[x] : row[x];
}

void dmd_yuv_to_bgra(const uint8_t *const planes[3], const size_t strides[3], uint32_t width, uint32_t height,
                     int chroma_shift_x, int chroma_shift_y, int bit_depth, int monochrome, dmd_matrix matrix,
                     int full_range, uint8_t *bgra, size_t bgra_bytes_per_row) {
    double kr, kb;
    matrix_weights(matrix, &kr, &kb);
    const double kg = 1.0 - kr - kb;
    const double scale = (double)(1 << (bit_depth - 8));
    const double maximum = (double)((1 << bit_depth) - 1);
    // Luma and chroma scales to 8-bit full-range units.
    const double y_scale = full_range ? 255.0 / maximum : 255.0 / (219.0 * scale);
    const double c_scale = full_range ? 255.0 / maximum : 255.0 / (224.0 * scale);
    const int32_t y_offset = full_range ? 0 : (int32_t)(16 * scale);
    const int32_t c_offset = 1 << (bit_depth - 1);
    const double one = 65536.0;
    const int32_t y_mul = (int32_t)lround(y_scale * one);
    const int32_t cr_r = (int32_t)lround(2.0 * (1.0 - kr) * c_scale * one);
    const int32_t cb_b = (int32_t)lround(2.0 * (1.0 - kb) * c_scale * one);
    const int32_t cr_g = (int32_t)lround(2.0 * (1.0 - kr) * kr / kg * c_scale * one);
    const int32_t cb_g = (int32_t)lround(2.0 * (1.0 - kb) * kb / kg * c_scale * one);
    const int32_t round = 1 << 15;

    for (uint32_t y = 0; y < height; y++) {
        const uint8_t *luma = planes[0] + (size_t)y * strides[0];
        uint8_t *out = bgra + (size_t)y * bgra_bytes_per_row;
        if (monochrome) {
            for (uint32_t x = 0; x < width; x++) {
                const uint8_t value = clamp_byte(((sample(luma, x, bit_depth) - y_offset) * y_mul + round) >> 16);
                out[4 * x] = value; out[4 * x + 1] = value; out[4 * x + 2] = value; out[4 * x + 3] = 255;
            }
            continue;
        }
        const uint8_t *cb_row = planes[1] + (size_t)(y >> chroma_shift_y) * strides[1];
        const uint8_t *cr_row = planes[2] + (size_t)(y >> chroma_shift_y) * strides[2];
        for (uint32_t x = 0; x < width; x++) {
            const int32_t luma_term = (sample(luma, x, bit_depth) - y_offset) * y_mul + round;
            const int32_t cb = sample(cb_row, x >> chroma_shift_x, bit_depth) - c_offset;
            const int32_t cr = sample(cr_row, x >> chroma_shift_x, bit_depth) - c_offset;
            out[4 * x] = clamp_byte((luma_term + cb * cb_b) >> 16);
            out[4 * x + 1] = clamp_byte((luma_term - cb * cb_g - cr * cr_g) >> 16);
            out[4 * x + 2] = clamp_byte((luma_term + cr * cr_r) >> 16);
            out[4 * x + 3] = 255;
        }
    }
}
