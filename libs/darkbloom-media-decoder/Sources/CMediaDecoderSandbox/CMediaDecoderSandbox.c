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

enum { SANDBOX_NAMED = 1 };

int dmd_enter_pure_computation_sandbox(void) {
    sandbox_init_fn init = (sandbox_init_fn)dlsym(RTLD_DEFAULT, "sandbox_init");
    sandbox_free_error_fn free_error = (sandbox_free_error_fn)dlsym(RTLD_DEFAULT, "sandbox_free_error");
    // `extern const char kSBXProfilePureComputation[]`: the symbol is the name itself.
    const char *profile = (const char *)dlsym(RTLD_DEFAULT, "kSBXProfilePureComputation");
    if (!init || !free_error || !profile || !*profile) return -2;
    char *error = NULL;
    const int result = init(profile, SANDBOX_NAMED, &error);
    if (error) free_error(error);
    return result == 0 ? 0 : -1;
}

int dmd_sandbox_check_self(const char *operation, int filter, const char *name) {
    sandbox_check_fn check = (sandbox_check_fn)dlsym(RTLD_DEFAULT, "sandbox_check");
    if (!check) return -2;
    const int result = filter == 0 ? check(getpid(), operation, 0) : check(getpid(), operation, filter, name);
    return result < 0 ? -1 : (result != 0);
}
