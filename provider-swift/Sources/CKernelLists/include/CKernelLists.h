#ifndef C_KERNEL_LISTS_H
#define C_KERNEL_LISTS_H

#include <stddef.h>

/// The kernels a Qwen4-35B-A3B load compiles on an M5 Ultra, as an xz file made
/// by scripts/kernel_list.py. Part of the signed executable.
const unsigned char *darkbloom_qwen4_m5_ultra_kernel_list(size_t *size);

#endif
