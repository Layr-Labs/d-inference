import Darwin
import Foundation
import XCTest
@testable import ProviderAppAttest

/// The registered-port handoff within this process. `WorkerProcessTests`
/// covers a spawned child that takes it.
final class WorkerSpawnHandoffTests: XCTestCase {
    private let slot = WorkerSpawnHandoff.slot

    /// Every registration slot. Each non-null entry is a send right the caller
    /// owns until `release`.
    private func lookup() -> [mach_port_t] {
        var array: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &array, &count) == KERN_SUCCESS, let array else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: array)), vm_size_t(Int(count) * MemoryLayout<mach_port_t>.size)) }
        return (0..<Int(count)).map { array[$0] }
    }

    private func release(_ ports: [mach_port_t]) {
        for port in ports where port != mach_port_t(MACH_PORT_NULL) { mach_port_deallocate(mach_task_self_, port) }
    }

    /// Which slots hold a right. Names are not compared across lookups.
    private func occupancy() -> [Bool] {
        let ports = lookup()
        defer { release(ports) }
        return ports.map { $0 != mach_port_t(MACH_PORT_NULL) }
    }

    func testHandoffIsRegisteredOnlyForTheSpawnAndRestored() throws {
        let before = occupancy()
        XCTAssertGreaterThan(before.count, slot)
        XCTAssertFalse(before[slot])
        let inbox = try WorkerPort()
        let right = try inbox.makeSendRight()
        let during: [mach_port_t] = try WorkerSpawnHandoff.spawning(with: right) {
            let ports = lookup()
            release(ports)
            return ports
        }
        XCTAssertEqual(during[slot], right.name)
        XCTAssertEqual(occupancy(), before)
    }

    /// The worker's side takes the handed right and clears every slot, so
    /// nothing it spawns inherits one. The parent's registration is restored
    /// after its spawn.
    func testTakeReturnsTheHandedRightAndClearsTheRegistration() throws {
        let before = occupancy()
        let inbox = try WorkerPort()
        let (taken, during) = try WorkerSpawnHandoff.spawning(with: inbox.makeSendRight()) {
            (try WorkerSpawnHandoff.take(), occupancy())
        }
        XCTAssertFalse(during.contains(true), "take clears every slot")
        XCTAssertEqual(occupancy(), before)
        try taken.send(Data("hello".utf8), deadline: WorkerDeadline(seconds: 1))
        XCTAssertEqual(try inbox.receive(deadline: WorkerDeadline(seconds: 1)).body, Data("hello".utf8))
    }

    func testTakeWithNothingHandedIsRefusedAndChangesNothing() throws {
        let before = occupancy()
        XCTAssertThrowsError(try WorkerSpawnHandoff.take()) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .unauthenticatedPeer)
        }
        XCTAssertEqual(occupancy(), before)
    }

    /// The parent never hands its right over a slot that holds another one,
    /// and leaves that registration as it was.
    func testSpawningRefusesAnOccupiedSlot() throws {
        var original = lookup()
        defer { release(original) }
        XCTAssertGreaterThan(original.count, slot)
        let squatter = try WorkerPort()
        let squatterRight = try squatter.makeSendRight()
        var occupied = original
        occupied[slot] = squatterRight.name
        XCTAssertEqual(mach_ports_register(mach_task_self_, &occupied, mach_msg_type_number_t(occupied.count)), KERN_SUCCESS)
        defer { _ = mach_ports_register(mach_task_self_, &original, mach_msg_type_number_t(original.count)) }
        var spawned = false
        XCTAssertThrowsError(try WorkerSpawnHandoff.spawning(with: WorkerPort().makeSendRight()) { spawned = true }) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .systemFailure)
        }
        XCTAssertFalse(spawned)
        let after = lookup()
        defer { release(after) }
        XCTAssertNotEqual(after[slot], mach_port_t(MACH_PORT_NULL), "the other registration stays")
        withExtendedLifetime(squatterRight) {}
    }
}
