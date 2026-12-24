#ifndef C_KERNEL_LISTS_H
#define C_KERNEL_LISTS_H

#include <stddef.h>

/// The kernels a Qwen4-35B-A3B load compiles on an M5 Ultra and on an M5 Max, and
/// those of a Gemma 4 26B load and its first requests on an M5 Ultra and an M3
/// Ultra, as xz files made by scripts/kernel_list.py. Part of the signed
/// executable.
const unsigned char *darkbloom_qwen4_m5_ultra_kernel_list(size_t *size);
const unsigned char *darkbloom_qwen4_m5_max_kernel_list(size_t *size);
const unsigned char *darkbloom_gemma4_m5_ultra_kernel_list(size_t *size);
const unsigned char *darkbloom_gemma4_m3_ultra_kernel_list(size_t *size);

#endif
