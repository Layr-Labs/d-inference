import Darwin
import Foundation

/// How the worker finds its parent's port. A new task inherits its parent's
/// registered ports (`mach_ports_register`), so the parent registers a send
/// right in `slot` only while it spawns the worker, keeping the other slots it
/// may itself have inherited. This says only where to send `hello`: who the
/// parent is, the worker learns from the audit trailer of `bind`. Another
/// child spawned in that window inherits the right too; a frame it sends is
/// refused, because the kernel names it as the sender. (An exception port is
/// no handoff: the kernel refuses one for a hardened child.)
enum WorkerSpawnHandoff {
    static let slot = Int(SERVICE_SLOT)
    private static let lock = NSLock()

    /// Runs `spawn` with `right` registered in `slot`, then restores the
    /// registration as it was. Refuses if `slot` is already in use.
    static func spawning<T>(with right: WorkerSendRight, _ spawn: () throws -> T) throws -> T {
        try lock.withLock {
            var original = try registered()
            defer { release(original) }
            guard original.count > slot, original[slot] == mach_port_t(MACH_PORT_NULL) else {
                throw AppAttestWorkerError.systemFailure
            }
            var handed = original
            handed[slot] = right.name
            guard mach_ports_register(mach_task_self_, &handed, mach_msg_type_number_t(handed.count)) == KERN_SUCCESS else {
                throw AppAttestWorkerError.systemFailure
            }
            // A failed restore cannot throw here without abandoning the
            // spawned child. It would leave the right registered for later
            // children of this process, whose frames the link refuses anyway.
            defer { _ = mach_ports_register(mach_task_self_, &original, mach_msg_type_number_t(original.count)) }
            return try spawn()
        }
    }

    /// The worker's side: takes the right in `slot` and clears the
    /// registration, so nothing the worker might spawn inherits it. With no
    /// right in `slot` it refuses and changes nothing.
    static func take() throws -> WorkerSendRight {
        var ports = try registered()
        guard ports.count > slot, ports[slot] != mach_port_t(MACH_PORT_NULL) else {
            release(ports)
            throw AppAttestWorkerError.unauthenticatedPeer
        }
        let right = WorkerSendRight(adopting: ports[slot])
        ports[slot] = mach_port_t(MACH_PORT_NULL)
        release(ports)
        guard mach_ports_register(mach_task_self_, nil, 0) == KERN_SUCCESS else { throw AppAttestWorkerError.systemFailure }
        return right
    }

    /// Every registration slot; each non-null entry is a send right the caller
    /// now owns.
    private static func registered() throws -> [mach_port_t] {
        var array: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &array, &count) == KERN_SUCCESS else { throw AppAttestWorkerError.systemFailure }
        guard let array else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: array)),
                          vm_size_t(Int(count) * MemoryLayout<mach_port_t>.size))
        }
        return (0..<Int(count)).map { array[$0] }
    }

    private static func release(_ ports: [mach_port_t]) {
        for port in ports where port != mach_port_t(MACH_PORT_NULL) { mach_port_deallocate(mach_task_self_, port) }
    }
}
