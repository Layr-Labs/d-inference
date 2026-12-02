#include "CSovereignHardware.h"

#include <stdatomic.h>
#include <stddef.h>

#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
#include <sys/sysctl.h>
#endif

#if defined(__aarch64__) || defined(__arm64__)
// In ARMv8.4-A FEAT_DIT, `MRS Xd, DIT` returns the DIT bit in bit 24.
#define SOVEREIGN_DIT_BIT_SHIFT 24U
#endif

bool sovereign_dit_supported(void) {
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
    // 0 = uninitialized, 1 = unsupported, 2 = supported
    static _Atomic int cached_state = 0;
    int state = atomic_load_explicit(&cached_state, memory_order_acquire);
    if (state != 0) {
        return state == 2;
    }

    int32_t value = 0;
    size_t length = sizeof(value);
    int supported = 0;
    if (sysctlbyname("hw.optional.arm.FEAT_DIT", &value, &length, NULL, 0) == 0 && value == 1) {
        supported = 1;
    }
    atomic_store_explicit(&cached_state, supported ? 2 : 1, memory_order_release);
    return supported == 1;
#else
    return false;
#endif
}

uint64_t sovereign_dit_read(void) {
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
    if (!sovereign_dit_supported()) {
        return 0;
    }
    uint64_t reg = 0;
    __asm__ volatile("mrs %0, dit" : "=r"(reg) : : "memory");
    return (reg >> SOVEREIGN_DIT_BIT_SHIFT) & 1ULL;
#else
    return 0;
#endif
}

uint64_t sovereign_dit_enter(void) {
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
    if (!sovereign_dit_supported()) {
        return 0;
    }
    uint64_t previous = sovereign_dit_read();
    if (previous == 0) {
        __asm__ volatile("msr dit, #1" : : : "memory");
    }
    return previous;
#else
    return 0;
#endif
}

void sovereign_dit_leave(uint64_t previous_state) {
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
    if (!sovereign_dit_supported()) {
        return;
    }
    if (previous_state == 0) {
        __asm__ volatile("msr dit, #0" : : : "memory");
    }
#else
    (void)previous_state;
#endif
}
