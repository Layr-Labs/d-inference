import Darwin

/// Mach exception handlers of this task and of the calling thread. A process
/// starts with the task-level handlers of the process that started it; one it
/// did not choose must never remain while it holds keys, prompts or answers.
public enum InheritedExceptionPorts {
    /// Every exception type a handler can be registered for: `EXC_MASK_ALL`
    /// (which Swift cannot import, and which on arm64 adds no machine-specific
    /// type) plus crash and corpse notifications, which it leaves out and
    /// which are the ones an abnormal exit raises.
    public static let everyException: exception_mask_t = [
        EXC_MASK_BAD_ACCESS, EXC_MASK_BAD_INSTRUCTION, EXC_MASK_ARITHMETIC, EXC_MASK_EMULATION,
        EXC_MASK_SOFTWARE, EXC_MASK_BREAKPOINT, EXC_MASK_SYSCALL, EXC_MASK_MACH_SYSCALL,
        EXC_MASK_RPC_ALERT, EXC_MASK_RESOURCE, EXC_MASK_GUARD, EXC_MASK_CRASH, EXC_MASK_CORPSE_NOTIFY,
    ].reduce(0) { $0 | exception_mask_t($1) }

    /// The exception types that have a live handler, as a mask.
    public struct Handlers: Equatable, Sendable {
        public let task: exception_mask_t
        public let thread: exception_mask_t
        /// Of those, the types whose handler exposes the process
        /// (`exposingTypes`): on an exception it would be sent the task and
        /// thread ports, or its reply would set the faulting thread's registers.
        public let exposingTask: exception_mask_t
        public let exposingThread: exception_mask_t

        public init(task: exception_mask_t, thread: exception_mask_t,
                    exposingTask: exception_mask_t = 0, exposingThread: exception_mask_t = 0) {
            self.task = task
            self.thread = thread
            self.exposingTask = exposingTask
            self.exposingThread = exposingThread
        }

        public var isEmpty: Bool { task == 0 && thread == 0 }

        /// A handler was present that exposes the process. A process started by
        /// launchd has only the system's identity-protected corpse-notification
        /// handler, so this one came from whoever started it.
        public var exposesProcess: Bool { exposingTask != 0 || exposingThread != 0 }
    }

    /// `EXCEPTION_IDENTITY_PROTECTED` or `EXCEPTION_STATE_IDENTITY_PROTECTED`,
    /// whatever the `MACH_EXCEPTION_*` option bits: the handler is sent an
    /// identity token, never a task or thread port.
    public static func isIdentityProtected(_ behavior: exception_behavior_t) -> Bool {
        let base = baseBehavior(behavior)
        return base == 4 /* EXCEPTION_IDENTITY_PROTECTED */ || base == 5 /* EXCEPTION_STATE_IDENTITY_PROTECTED */
    }

    /// `EXCEPTION_STATE`, `EXCEPTION_STATE_IDENTITY` or
    /// `EXCEPTION_STATE_IDENTITY_PROTECTED`: the kernel applies the thread
    /// state in the handler's reply to the faulting thread, for every
    /// exception type except a corpse notification (`exception_deliver`).
    public static func setsThreadState(_ behavior: exception_behavior_t) -> Bool {
        let base = baseBehavior(behavior)
        return base == 2 || base == 3 || base == 5
    }

    /// The types in `mask` whose handler, registered with `behavior`, exposes
    /// the process: all of them when it is sent ports, those other than a
    /// corpse notification when its reply sets registers, none otherwise.
    public static func exposingTypes(_ mask: exception_mask_t, behavior: exception_behavior_t) -> exception_mask_t {
        if !isIdentityProtected(behavior) { return mask }
        if setsThreadState(behavior) { return mask & ~exception_mask_t(EXC_MASK_CORPSE_NOTIFY) }
        return 0
    }

    private static func baseBehavior(_ behavior: exception_behavior_t) -> UInt32 {
        let options: UInt32 = 0x8000_0000 | 0x4000_0000 | 0x2000_0000 // CODES | ERRORS | BACKTRACE_PREFERRED
        return UInt32(bitPattern: behavior) & ~options
    }

    /// The live handlers now, or nil when the kernel refuses either query.
    public static func current() -> Handlers? {
        guard let taskMasks = liveHandlerMasks({ masks, count, ports, behaviors, flavors in
            task_get_exception_ports(mach_task_self_, everyException, masks, count, ports, behaviors, flavors)
        }) else { return nil }
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        guard let threadMasks = liveHandlerMasks({ masks, count, ports, behaviors, flavors in
            thread_get_exception_ports(thread, everyException, masks, count, ports, behaviors, flavors)
        }) else { return nil }
        return Handlers(task: taskMasks.live, thread: threadMasks.live,
                        exposingTask: taskMasks.exposing, exposingThread: threadMasks.exposing)
    }

    /// Removes every task-level handler and every handler of the calling
    /// thread. Exceptions then go to the system's own handlers. True when the
    /// kernel accepted both removals.
    public static func removeAll() -> Bool {
        let behavior = exception_behavior_t(EXCEPTION_DEFAULT)
        let flavor = thread_state_flavor_t(THREAD_STATE_NONE)
        let taskResult = task_set_exception_ports(mach_task_self_, everyException, mach_port_t(MACH_PORT_NULL), behavior, flavor)
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        let threadResult = thread_set_exception_ports(thread, everyException, mach_port_t(MACH_PORT_NULL), behavior, flavor)
        return taskResult == KERN_SUCCESS && threadResult == KERN_SUCCESS
    }

    private typealias Query = (
        exception_mask_array_t, UnsafeMutablePointer<mach_msg_type_number_t>, exception_handler_array_t,
        exception_behavior_array_t, exception_flavor_array_t
    ) -> kern_return_t

    /// Runs one handler query and releases every send right it returned: the
    /// types with a live handler, and those whose handler exposes the process.
    private static func liveHandlerMasks(_ query: Query) -> (live: exception_mask_t, exposing: exception_mask_t)? {
        let capacity = Int(EXC_TYPES_COUNT)
        var masks = [exception_mask_t](repeating: 0, count: capacity)
        var ports = [mach_port_t](repeating: mach_port_t(MACH_PORT_NULL), count: capacity)
        var behaviors = [exception_behavior_t](repeating: 0, count: capacity)
        var flavors = [thread_state_flavor_t](repeating: 0, count: capacity)
        var count = mach_msg_type_number_t(capacity)
        let result = query(&masks, &count, &ports, &behaviors, &flavors)
        guard result == KERN_SUCCESS else { return nil }
        var live: exception_mask_t = 0
        var exposing: exception_mask_t = 0
        for index in 0 ..< min(Int(count), capacity) {
            let port = ports[index]
            guard port != mach_port_t(MACH_PORT_NULL) else { continue }
            // `MACH_PORT_DEAD`: the receiver is gone, nothing can be delivered.
            if port != mach_port_t.max {
                live |= masks[index]
                exposing |= exposingTypes(masks[index], behavior: behaviors[index])
            }
            mach_port_deallocate(mach_task_self_, port)
        }
        return (live, exposing)
    }
}
