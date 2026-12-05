// Copyright © 2026 Eigen Labs.
#include "CMediaDecoderSandbox.h"

#include <dlfcn.h>
#include <stdint.h>
#include <unistd.h>

// sandbox_init is deprecated in the SDK headers and sandbox_check is not in
// them; both stay exported by libsystem_sandbox. Looked up at run time so the
// build needs neither declaration.
typedef int (*sandbox_init_fn)(const char *profile, uint64_t flags, char **errorbuf);
typedef void (*sandbox_free_error_fn)(char *errorbuf);
typedef int (*sandbox_check_fn)(pid_t pid, const char *operation, int type, ...);

// Apple's named "pure-computation" profile (kSBXProfilePureComputation, with
// SANDBOX_NAMED) would serve, but macOS 27.2 kills a process inside
// sandbox_init when it enters that profile; 27.0 does not. A profile string
// enters through the same call on both, and this one denies everything the
// named profile denies and more: the helper only computes on what arrives on
// its inherited socket.
static const char helper_profile[] = "(version 1)(deny default)";

int dmd_enter_sandbox(void) {
    sandbox_init_fn init = (sandbox_init_fn)dlsym(RTLD_DEFAULT, "sandbox_init");
    sandbox_free_error_fn free_error = (sandbox_free_error_fn)dlsym(RTLD_DEFAULT, "sandbox_free_error");
    if (!init || !free_error) return -2;
    char *error = NULL;
    // Flags 0: `profile` is the profile's text, not a name.
    const int result = init(helper_profile, 0, &error);
    if (error) free_error(error);
    return result == 0 ? 0 : -1;
}

int dmd_sandbox_check_self(const char *operation, int filter, const char *name) {
    sandbox_check_fn check = (sandbox_check_fn)dlsym(RTLD_DEFAULT, "sandbox_check");
    if (!check) return -2;
    const int result = filter == 0 ? check(getpid(), operation, 0) : check(getpid(), operation, filter, name);
    return result < 0 ? -1 : (result != 0);
}
