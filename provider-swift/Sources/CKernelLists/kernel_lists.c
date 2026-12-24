#include "CKernelLists.h"

#pragma clang diagnostic ignored "-Wc23-extensions"

static const unsigned char qwen4_m5[] = {
#embed "qwen4-m5-ultra.jsonl.xz"
};

static const unsigned char qwen4_m5_max[] = {
#embed "qwen4-m5-max.jsonl.xz"
};

static const unsigned char gemma4_m5[] = {
#embed "gemma4-m5-ultra.jsonl.xz"
};

static const unsigned char gemma4_m3_ultra[] = {
#embed "gemma4-m3-ultra.jsonl.xz"
};

static const unsigned char inkling2_m5[] = {
#embed "inkling2-m5-ultra.jsonl.xz"
};

static const unsigned char inkling2_m3_ultra[] = {
#embed "inkling2-m3-ultra.jsonl.xz"
};

const unsigned char *darkbloom_qwen4_m5_ultra_kernel_list(size_t *size) {
    *size = sizeof(qwen4_m5);
    return qwen4_m5;
}

const unsigned char *darkbloom_qwen4_m5_max_kernel_list(size_t *size) {
    *size = sizeof(qwen4_m5_max);
    return qwen4_m5_max;
}

const unsigned char *darkbloom_gemma4_m5_ultra_kernel_list(size_t *size) {
    *size = sizeof(gemma4_m5);
    return gemma4_m5;
}

const unsigned char *darkbloom_gemma4_m3_ultra_kernel_list(size_t *size) {
    *size = sizeof(gemma4_m3_ultra);
    return gemma4_m3_ultra;
}

const unsigned char *darkbloom_inkling2_m5_ultra_kernel_list(size_t *size) {
    *size = sizeof(inkling2_m5);
    return inkling2_m5;
}

const unsigned char *darkbloom_inkling2_m3_ultra_kernel_list(size_t *size) {
    *size = sizeof(inkling2_m3_ultra);
    return inkling2_m3_ultra;
}
