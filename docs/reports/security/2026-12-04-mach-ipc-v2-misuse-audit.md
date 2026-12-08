# Mach IPC misuse under Apple's platform restrictions (IPC policy V2)

> Last updated: 2026-12-04

Security review, for provider maintainers, of every direct Mach, IOKit and XPC
call in the provider, the process-hardening and cluster libraries and the
pinned MLX stack against the rules XNU enforces under IPC policy V2, plus a
local run of the release-configuration CLI under that policy. It records `dev`
at `071a7f49d`, with the MLX submodules at that commit's `libs/` gitlinks.

## Conclusion

No call site misuses Mach ports in a way IPC policy V2 makes fatal. The review
checked 122 direct calls in 35 files. None releases a right twice or one it
does not hold (R2), drops the last reference of a pinned self port (R3), moves
an immovable port (R4), hand-builds a Mach message or reply port (R5), or sends
out-of-line port arrays (R6). No change to the MLX forks is needed.

The release-configuration CLI, signed ad hoc with the platform-restriction
entitlements of [d-inference#2866](https://github.com/Layr-Labs/d-inference/pull/2866),
ran under IPC policy `0x303` (V2) through three starts, 35 synthetic requests
and `darkbloom runtime-smoke` with no guard crash. A positive control that
breaks R2, signed the same way, was killed.

One reporting error was found in #2866; see
[Policy version decoding](#policy-version-decoding).

## Rules applied

XNU source: [`apple-oss-distributions/xnu` tag `xnu-12377.121.6`](https://github.com/apple-oss-distributions/xnu/tree/xnu-12377.121.6).
"Fatal" means the kernel raises a Mach-port `EXC_GUARD` that the task cannot survive.

| Rule | Kernel behavior | Where XNU enforces it | Under V2 |
|---|---|---|---|
| R0 | A signature with `com.apple.security.hardened-process.platform-restrictions-string` "2" sets platform-restrictions version 2; the IPC policy is then `DEFAULT \| ENHANCED \| ENHANCED_V2` = `0x303`. The version is a value in bits 8–10 (V0 `0x100`, V1 `0x200`, V2 `0x300`, V3 `0x400`), not a set of flags. | `bsd/kern/kern_exec.c` `imgact_setup_platform_restrictions`; `osfmk/ipc/ipc_policy.c` `ipc_policy_for_task`; `osfmk/ipc/ipc_types.h` `ipc_space_policy_t` | — |
| R1 | A task at V1 or above gets `task_exc_guard_default`, which makes every Mach-port guard fatal (`TASK_EXC_GUARD_MP_FATAL`; the test Mac's `kern.task_exc_guard_default` is `153` = `0x99`). Third-party tasks below V1 get none of these guards. | `osfmk/kern/task.c` `task_set_exc_guard_default`; `osfmk/ipc/ipc_policy.c` `mach_port_guard_exception` | turns R2–R6 fatal |
| R2 | Releasing or changing references on a name the task does not hold, with the wrong right, or below zero: `kGUARD_EXC_INVALID_NAME`, `INVALID_RIGHT`, `INVALID_VALUE`. `MACH_PORT_NULL` and `MACH_PORT_DEAD` are no-ops. | `osfmk/ipc/mach_port.c` `mach_port_deallocate_kernel`, `mach_port_mod_refs`; `osfmk/ipc/ipc_right.c` `ipc_right_dealloc`, `ipc_right_delta` | fatal |
| R3 | Dropping the last reference of a pinned send right (the task's and each thread's self port) by release, `mod_refs`, destroy or move: `kGUARD_EXC_MOD_REFS`. | `osfmk/ipc/ipc_policy.c` `mach_port_guard_exception_pinned` (`ICP_OPTIONS_PINNED_1P_HARD`); pinned copyouts in `osfmk/kern/ipc_tt.c`, `bsd/kern/kern_exec.c`, `bsd/pthread/pthread_workqueue.c` | fatal |
| R4 | Moving an immovable control port to another task: `kGUARD_EXC_IMMOVABLE`. Sending it to a kernel object (an IOKit or MIG call) is allowed. | `osfmk/kern/task.c` `task_set_ctrl_port_default`; `osfmk/ipc/ipc_policy.c` `mach_port_guard_exception_immovable`; `osfmk/ipc/ipc_kmsg.c` (a kobject destination sets `IPC_OBJECT_COPYIN_FLAGS_ALLOW_IMMOVABLE_SEND`) | fatal |
| R5 | A message to a kernel object whose reply port is not a reply port (V1), or to the bootstrap port whose reply port is not a reply or weak reply port (V2), is refused. Libsystem's MIG stubs build their reply port with `MPO_REPLY_PORT`; the `mach_reply_port()` trap returns an ordinary port and would fail this. | `osfmk/ipc/ipc_policy.c` `ipc_validate_local_port`; `libsyscall/mach/mig_reply_port.c` `mig_get_reply_port`; `osfmk/kern/ipc_tt.c` `mach_reply_port` | fatal |
| R6 | Out-of-line port arrays: only `MACH_MSG_TYPE_COPY_SEND`, at most one per message, and only to a port that accepts them: `kGUARD_EXC_INVALID_OPTIONS`. | `osfmk/ipc/ipc_kmsg.c` (OOL ports descriptor copyin); `osfmk/ipc/ipc_policy.c` `ipc_validate_kmsg_header_from_user` | fatal |
| R7 | Calling `thread_set_state` from another task on a thread that is inside a Mach exception handler. | `osfmk/kern/thread_act.c` (`exception_tss_policy_level`) | fatal |
| R8 | An exception handler that would be sent the task port is refused while SIP is on; clearing handlers with `MACH_PORT_NULL` is allowed. | `osfmk/kern/ipc_tt.c` `exception_is_identity_protected` | refused |
| R9 | Not a guard: send-right references peg at `MACH_PORT_UREFS_MAX` and stay there, so a never-released `mach_host_self()` reference only leaks. | `osfmk/ipc/ipc_right.c` (`ipc_right_copyout_any_send`, `ipc_right_dealloc`) | no effect |

## Call sites

`git grep -P` searched `provider-swift/Sources`, `libs/darkbloom-*/Sources`,
`libs/mlx-swift-lm/Libraries` and `libs/mlx-swift/Source`, including the
nested MLX core (`libs/mlx-swift/Source/Cmlx/mlx`) and `mlx-c`
(`libs/mlx-swift/Source/Cmlx/mlx-c`), for direct calls in four groups:

- Mach: `mach_*`, `task_*`, `thread_*`, `host_*`, `vm_allocate`,
  `vm_deallocate`, `semaphore_*`, `bootstrap_*`.
- IOKit: `IOService*`, `IOObject*`, `IOIterator*`, `IORegistry*`,
  `IOConnect*`, `IONotificationPort*`, the system-power calls,
  `IOPMAssertion*`, `IOPS*`.
- XPC: `xpc_*`, `NSXPCConnection`, `NSXPCListener`.
- `dlopen` of a system library.

Type initializers such as `mach_port_t(` are not counted, nor is vendored test
code the build excludes (`libs/mlx-swift/Source/Cmlx/fmt/test`). A second
search for port-carrying interfaces (`mach_msg`, `CFMachPort`, `NSMachPort`,
Mach dispatch sources, `fileport_*`, spawn-attribute ports, shared-event
handles) found none in compiled code. IOKit library behavior is from
[`apple-oss-distributions/IOKitUser` tag `IOKitUser-100231.120.3`](https://github.com/apple-oss-distributions/IOKitUser/tree/IOKitUser-100231.120.3).

"Rules" names the rows above that could apply; "Safe because" says why the
calls do not trip them.

| Code | Calls | Rules | Safe because |
|---|---|---|---|
| `libs/darkbloom-process-hardening/Sources/DarkbloomProcessHardening/InheritedExceptionPorts.swift` (`current`, `removeAll`, `liveHandlerMask`) | `task_get_exception_ports`, `thread_get_exception_ports`, `task_set_exception_ports`, `thread_set_exception_ports`, `mach_thread_self`, `mach_port_deallocate` ×3 | R2, R3, R8 | Each right a query returns is released once; `MACH_PORT_DEAD` is a no-op. `mach_thread_self()` adds a reference that is then released; the pinned reference the thread already holds is never dropped. Handlers are only cleared with `MACH_PORT_NULL`. |
| `provider-swift/Sources/DarkbloomFanCore/SMCBackend.swift` (`SMCBackend`) | `IOServiceMatching`, `IOServiceGetMatchingService`, `IOObjectRelease`, `IOServiceOpen`, `IOServiceClose`, `IOConnectCallStructMethod` | R2, R4 | The service is released once (`defer`); the connection is closed once in `deinit`. `IOServiceOpen` sends `mach_task_self_` to a kernel object, which R4 allows. |
| `provider-swift/Sources/ProviderCore/KVCacheRAM/SystemSleepRelease.swift`, `provider-swift/Sources/DarkbloomFanHelper/FanPowerMonitor.swift` | `IORegisterForSystemPower`, `IONotificationPortSetDispatchQueue`, `IONotificationPortGetRunLoopSource`, `IOAllowPowerChange`, `IODeregisterForSystemPower`, `IONotificationPortDestroy`, `IOServiceClose` | R2 | Teardown follows IOKitUser's own order (`pwr_mgt.subproj/IOPMLib.c`): `IODeregisterForSystemPower` releases and zeroes the notifier, then the port and connection are released once each. |
| `provider-swift/Sources/DarkbloomHardwareLoad/` (`GPUStatisticsReader`, `ANEPowerProbe`, `GPUClientScanner`, `TopologyProbe`, `GPUFrequencyTable`, `RegistryProperty`, `ProviderGPUShare`) | `IOServiceMatching`, `IOServiceGetMatchingService(s)`, `IORegistryEntryFromPath`, `IORegistryEntryGetChildIterator`, `IOIteratorNext`, `IORegistryEntryCreateCFProperty`, `IORegistryEntryGetName`, `IORegistryEntryGetRegistryEntryID`, `IOObjectRelease` | R2 | Each object these return is owned and released once; the property and name reads borrow a held entry. `GPUFrequencyTable.read` reads one extra entry on an early return and does not release it: a leak, not a guard. |
| `provider-swift/Sources/DarkbloomHardwareLoad/IOReportLibrary.swift`, `SoCCounters.swift` | `dlopen("/usr/lib/libIOReport.dylib")`, IOReport subscription and samples | R2 (inside Apple's library) | Only Core Foundation objects reach provider code; each created object is taken once, and the subscription is released once in `IOReportSubscription.deinit`. |
| `provider-swift/Sources/ProviderCore/System/InferencePowerAssertion.swift`, `NetworkPowerAssertion.swift` | `IOPMAssertionCreateWithName`, `IOPMAssertionRelease` | R5 (inside Apple's library) | The assertion ID is an integer, not a port name; each is released once and zeroed. IOKitUser sends the power-management messages. |
| `provider-swift/Sources/ProviderCore/Inference/Performance/Deadline/DeadlinePowerPolicyReader.swift`, `provider-swift/Sources/darkbloom/Sandbox/SandboxHostProbe.swift`, `provider-swift/Sources/ProviderBenchmark/SchedulerPrefillDecisionMetadata.swift`, `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resources/QwenResidentRequestResources.swift` | `IOPSCopyPowerSourcesInfo`, `IOPSCopyPowerSourcesList`, `IOPSGetProvidingPowerSourceType`, `IOPSGetPowerSourceDescription` | — | Core Foundation values under the create/get rule; no port name reaches provider code. |
| `provider-swift/Sources/DarkbloomHardwareLoad/CPULoadSampler.swift`, `MemorySampler.swift`, `provider-swift/Sources/ProviderCore/Hardware/SystemMetrics.swift`, `provider-swift/Sources/ProviderCore/Inference/Memory/SystemMemory.swift` | `host_statistics64`, `host_processor_info`, `host_page_size`, `mach_host_self`, `vm_deallocate` | R5, R9 | Kernel MIG calls through Libsystem's stubs. The host reference is never released (R9: leak only). `vm_deallocate` frees exactly the buffer `host_processor_info` returned. |
| `provider-swift/Sources/ProviderAppAttest/Worker/WorkerPeerIdentity.swift` | `task_info(TASK_AUDIT_TOKEN)` | R5 | Kernel MIG call; the Libsystem stub supplies the reply port. |
| `provider-swift/Sources/darkbloom/FanActivityLease.swift`, `provider-swift/Sources/darkbloom/Fan/FanHelperClient.swift`, `provider-swift/Sources/DarkbloomFanHelper/FanXPCService.swift` | `NSXPCConnection`, `NSXPCListener(machServiceName:)` | R5 | Foundation and libxpc own the bootstrap messages and reply ports. |
| `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resources/QwenDenseStageLoadResources.swift` (`observeOS`) | `mach_host_self`, `host_page_size`, `host_statistics64`, `mach_port_deallocate` | R2 | Releases exactly the one host reference it took. |
| `libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkStatusExchange.swift`, `libs/darkbloom-cluster/Sources/DarkbloomClusterProcess/ClusterOrphanWiredGuard.swift` | `mach_host_self`, `host_statistics64`, `host_page_size` | R9 | The host reference is never released: a leak only. |
| `libs/darkbloom-cluster/Sources/DarkbloomClusterRemote/ClusterLinkInterfacePolicy.swift` (`isThunderboltPort`), `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Placement/ClusterDeviceProfileSampler.swift` (`gpuCoreCount`) | `IOServiceGetMatchingService(s)`, `IORegistryEntryGetParentEntry`, `IOObjectConformsTo`, `IORegistryEntryCreateCFProperty`, `IOIteratorNext`, `IOObjectRelease` | R2 | Each owned object is released once. |
| `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Support/ProcessForcedExit.swift` (`armExtensionNotice`) | `semaphore_create`, `semaphore_wait`, `semaphore_signal`, `semaphore_destroy` | R2 | The task's own semaphore; destroyed once, only when its thread could not start. |
| `libs/darkbloom-cluster/Sources/DarkbloomClusterRuntime/Models/Qwen/Resident/QwenResidentStageTransferCheck.swift`, `libs/darkbloom-cluster-worker/Sources/DarkbloomClusterWorker/Startup/GLM5NextCalibrationCommand.swift` | `task_info(TASK_VM_INFO)` | R5 | Kernel MIG call. |
| `libs/mlx-swift-lm/Libraries/MLXLLM/Models/GLM5NextKDAPrefillKernel.swift` (`gpuCoreCount`) | `IOServiceMatching`, `IOServiceGetMatchingServices`, `IOIteratorNext`, `IORegistryEntryCreateCFProperty`, `IOObjectRelease` | R2 | Each owned object is released once. |
| MLX core (`libs/mlx-swift/Source/Cmlx/mlx/mlx`, which the provider compiles) | none | — | Metal through metal-cpp (`MTL::SharedEvent` without a shared-event handle, `MTL::ResidencySet`); `<mach/vm_page_size.h>` for the page size only. |
| JACCL (`libs/mlx-swift/Source/Cmlx/mlx/mlx/distributed/jaccl/lib/jaccl/rdma.cpp`) | `dlopen("librdma.dylib")`, ibverbs | R2 (inside Apple's library) | No direct Mach call. `Connection` and `SharedBuffer` are move-only and close each verbs object once, so the library never closes a connection twice. |
| `libs/mlx-swift/Source/Cmlx/mlx-c`, `libs/mlx-swift/Source/MLX`, `libs/mlx-swift/Source/MLXNN` | none | — | `MLXArray+Init.swift` names `IOSurface` only in a doc comment. |
| Swift packages (`provider-swift/Package.resolved`) | swift-system `MachPort.swift` only | — | Nothing in the build uses `Mach.Port`. |

## Runtime measurement

| Item | Value |
|---|---|
| Mac | Apple M5 Max, 128 GB, macOS 27.0 (26A428), SIP enabled; boot and security settings unchanged |
| Source | `dev` at `071a7f49d` with d-inference#2866 (`e6dc4f163`) and [d-inference#2922](https://github.com/Layr-Labs/d-inference/pull/2922) (`5556e95bd`) merged locally, not pushed |
| Build | `swift build -c release --product darkbloom` with the release `-stack_size 0x800000` linker flag; the source-built `mlx.metallib` beside it |
| Signature | Ad hoc, hardened runtime. Entitlements: #2866's `com.apple.security.hardened-process`, `…enhanced-security-version-string` "2", `…platform-restrictions-string` "2" and `…no-guard-objects`, plus network client and server. The three profile-gated keys of `provider-swift/entitlements.plist` (application identifier, push environment, keychain groups) were left out. |
| Policy readback | `darkbloom --report-startup-hardening`: `ipc_policy` 771 (`0x303`, V2), `platform_restrictions` true, `applied` and `clean` true, no inherited handler left |
| Model | `gemma-4-26b-qat-4bit`, a local copy under an isolated `HOME` |
| Starts | Three `darkbloom start --local` runs (one start, two restarts), each loading, hashing and warming the model, then stopped by `SIGINT` |
| Requests | 35 synthetic requests: short, 3.2k-token prefill, shared-prefix and exact repeats, multi-turn, streamed, four concurrent, a 400-token decode, and three 9,806-token prefills |
| Runtime smoke | `darkbloom runtime-smoke` passed its four stages |
| Guard crashes | 0 `darkbloom` crash reports created after the start, in `~/Library/Logs/DiagnosticReports`, `/Library/Logs/DiagnosticReports` and both `Retired` folders. Counted only; none opened. |

Positive control, built and signed the same way:

| Signature | `TASK_IPC_SPACE_POLICY_INFO` | Releasing a name the task does not hold |
|---|---|---|
| Hardened runtime only | `0x103` (V0) | `KERN_INVALID_NAME`; the process continues |
| With #2866's four keys | `0x303` (V2) | Killed (exit 137); one `EXC_GUARD` report |

With inherited exception handlers in place, the control's report went to
`~/Library/Logs/DiagnosticReports`; after the control cleared them, as
`darkbloom`'s startup hardening does, it went to
`/Library/Logs/DiagnosticReports`. On the test Mac that folder is readable by
root, `_analyticsusers` and, through it, admin accounts only.

## Policy version decoding

#2866 at `e6dc4f163` printed `ipc_policy_version` 1 for policy `0x303`: its
decoder tests `0x200` and `0x400` as flags. By R0, `0x303` is V2 and `0x403` is
V3.

## Limits

- No Developer ID, notarized or provisioned signature was used, so the three
  profile-gated entitlements were absent. A run with such a signature on a test
  Mac remains to be done.
- Not run under V2: the enclave CLI, the root fan helper, the cluster worker,
  JACCL RDMA between two Macs, launchd starts and updates, Apple's App Attest
  and DeviceCheck services, and system sleep (`SystemSleepRelease`).
- Cross-request prefix reuse was not exercised: every response reported 0
  cached tokens under the model's local cache policy.
- The rules come from `xnu-12377.121.6`; the running macOS 27.0 kernel can
  differ, and the runtime run is the only evidence for it.
- Calls inside Apple's frameworks (Metal, Foundation, libxpc, IOKitUser) were
  not reviewed; the runtime run exercises the ones the CLI reaches.
- A guard crash after startup hardening writes its report to the system
  folder, so an account without admin rights cannot count it.
