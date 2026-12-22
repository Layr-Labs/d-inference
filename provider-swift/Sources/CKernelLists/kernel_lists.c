#include "CKernelLists.h"

#pragma clang diagnostic ignored "-Wc23-extensions"

static const unsigned char qwen4_m5[] = {
#embed "qwen4-m5-ultra.jsonl.xz"
};

const unsigned char *darkbloom_qwen4_m5_ultra_kernel_list(size_t *size) {
    *size = sizeof(qwen4_m5);
    return qwen4_m5;
}
