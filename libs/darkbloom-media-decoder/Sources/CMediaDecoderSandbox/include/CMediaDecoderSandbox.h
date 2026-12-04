// Copyright © 2026 Eigen Labs.
#ifndef C_MEDIA_DECODER_SANDBOX_H
#define C_MEDIA_DECODER_SANDBOX_H

/// Enters the system's "pure-computation" sandbox profile (sandbox_init with
/// kSBXProfilePureComputation): no file, network, process or service access.
/// 0 on success; -1 when it failed, -2 when libsystem lacks the calls.
int dmd_enter_pure_computation_sandbox(void);

/// sandbox_check for this process, a policy query that performs no access:
/// whether the process is sandboxed (operation NULL), or whether `operation`
/// on `name` would be denied. `filter` is 0 (none), 1 (path) or 2 (global
/// service name). 1 for sandboxed/denied, 0 for not, negative on failure.
int dmd_sandbox_check_self(const char *operation, int filter, const char *name);

#endif
