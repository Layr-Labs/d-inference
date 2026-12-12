#include "CSovereignHardware.h"

#if defined(__APPLE__) && defined(__aarch64__)
#include <pthread.h>
#include <sys/sysctl.h>

static pthread_once_t dit_probe_once = PTHREAD_ONCE_INIT;
static bool dit_supported;

static void probe_dit(void) {
    int value = 0;
    size_t length = sizeof(value);
    dit_supported = sysctlbyname("hw.optional.arm.FEAT_DIT", &value, &length, NULL, 0) == 0
        && length == sizeof(value) && value == 1;
}
#endif

bool sovereign_dit_supported(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    pthread_once(&dit_probe_once, probe_dit);
    return dit_supported;
#else
    return false;
#endif
}

uint64_t sovereign_dit_read(void) {
#if defined(__APPLE__) && defined(__aarch64__)
    if (sovereign_dit_supported()) {
        uint64_t value;
        __asm__ volatile("mrs %0, dit" : "=r"(value) : : "memory");
        return (value >> 24) & 1;
    }
#endif
    return 0;
}

uint64_t sovereign_dit_enter(void) {
    uint64_t previous = sovereign_dit_read();
#if defined(__APPLE__) && defined(__aarch64__)
    if (previous == 0 && sovereign_dit_supported()) {
        __asm__ volatile("msr dit, #1" : : : "memory");
    }
#endif
    return previous;
}

bool sovereign_dit_enter_verified(uint64_t *previous_state) {
    if (!previous_state || !sovereign_dit_supported()) {
        return false;
    }
    *previous_state = sovereign_dit_enter();
    return sovereign_dit_read() == 1;
}

void sovereign_dit_leave(uint64_t previous_state) {
#if defined(__APPLE__) && defined(__aarch64__)
    if (previous_state == 0 && sovereign_dit_supported()) {
        __asm__ volatile("msr dit, #0" : : : "memory");
    }
#else
    (void)previous_state;
#endif
}
