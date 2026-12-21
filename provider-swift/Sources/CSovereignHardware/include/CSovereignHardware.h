#ifndef C_SOVEREIGN_HARDWARE_H
#define C_SOVEREIGN_HARDWARE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

bool sovereign_dit_supported(void);
uint64_t sovereign_dit_read(void);
uint64_t sovereign_dit_enter(void);
bool sovereign_dit_enter_verified(uint64_t *previous_state);
void sovereign_dit_leave(uint64_t previous_state);

#ifdef __cplusplus
}
#endif

#endif
