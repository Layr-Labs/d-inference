### The App Attest worker candidate authenticates the sender of every frame

The supervised worker candidate (`DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION`) and its parent now exchange Mach messages instead of using a Unix socket. Each side receives every frame with the kernel's audit token of the task that sent it. Each side accepts frames only from the exact task it authenticated at the start: the parent's child, or the worker's parent, running the same signed code. A frame from any other process is refused, even when that process holds a send right to the port.

The worker takes the coordinator scope, the endpoint key and the qualification switch from its parent's first authenticated frame, not from its startup pipe. With that, the worker candidate also signs App Attest transcript version 4.
