#ifndef C_SOVEREIGN_HARDWARE_H
#define C_SOVEREIGN_HARDWARE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Returns true when compiled for AArch64 and the host CPU reports `FEAT_DIT`
/// (Data Independent Timing, ARMv8.4-A). On macOS Apple Silicon this queries
/// `hw.optional.arm.FEAT_DIT` via `sysctlbyname` once and caches the result.
/// Returns false on non-AArch64 architectures or CPUs without `FEAT_DIT`.
bool sovereign_dit_supported(void);

/// Reads the current thread's `PSTATE.DIT` bit: returns 1 when enabled, 0 when
/// disabled or unsupported.
uint64_t sovereign_dit_read(void);

/// Enables `PSTATE.DIT` (`msr dit, #1`) when supported, returning the previous
/// `PSTATE.DIT` value (0 or 1) so nested callers can restore it cleanly.
/// Acts as a compiler memory barrier around sensitive constant-time operations.
uint64_t sovereign_dit_enter(void);

/// Restores `PSTATE.DIT` to `previous_state`. Only executes `msr dit, #0` when
/// `previous_state == 0` and `FEAT_DIT` is supported, preserving outer scopes.
void sovereign_dit_leave(uint64_t previous_state);

#ifdef __cplusplus
}
#endif

#endif /* C_SOVEREIGN_HARDWARE_H */
