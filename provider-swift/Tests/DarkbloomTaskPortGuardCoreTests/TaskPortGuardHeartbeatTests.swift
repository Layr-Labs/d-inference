import DarkbloomTaskPortGuardCore
import Foundation
import Testing

@Suite("Task port guard heartbeat")
struct TaskPortGuardHeartbeatTests {
    @Test func aHeartbeatIsOneLineOfCountsOnly() throws {
        let heartbeat = TaskPortGuardHeartbeat(sequence: 3, endpointSecurity: .active, deniedControl: 2, deniedRead: 1)
        let line = try TaskPortGuardHeartbeatCoding.encodeLine(heartbeat)
        #expect(String(decoding: line, as: UTF8.self)
            == #"{"denied_control":2,"denied_read":1,"endpoint_security":"active","sequence":3,"version":1}"# + "\n")
        #expect(try TaskPortGuardHeartbeatCoding.decodeLine(line.dropLast()) == heartbeat)
    }

    @Test func anotherFormatOrAnOverlongLineIsRefused() throws {
        let future = try TaskPortGuardHeartbeatCoding.encodeLine(
            TaskPortGuardHeartbeat(sequence: 1, endpointSecurity: .active, version: 2))
        #expect(throws: TaskPortGuardChannelError.unsupportedVersion(2)) {
            try TaskPortGuardHeartbeatCoding.decodeLine(future.dropLast())
        }
        let long = Data(repeating: 0x20, count: TaskPortGuardHeartbeatCoding.maximumLineBytes + 1)
        #expect(throws: TaskPortGuardChannelError.lineTooLong) { try TaskPortGuardHeartbeatCoding.decodeLine(long) }
    }

    @Test func theLineBufferSplitsAcrossReadsAndRefusesARunawayLine() throws {
        var buffer = TaskPortGuardLineBuffer()
        #expect(try buffer.append(Data("ab".utf8)).isEmpty)
        #expect(try buffer.append(Data("c\nd\nef".utf8)) == [Data("abc".utf8), Data("d".utf8)])
        #expect(try buffer.append(Data("\n".utf8)) == [Data("ef".utf8)])
        #expect(throws: TaskPortGuardChannelError.lineTooLong) {
            try buffer.append(Data(repeating: 0x41, count: TaskPortGuardHeartbeatCoding.maximumLineBytes + 1))
        }
    }

    @Test func aHeartbeatCountsOnlyInSequenceAndUntilItIsStale() throws {
        var record = TaskPortGuardHeartbeatRecord(staleAfter: 15)
        let first = TaskPortGuardHeartbeat(sequence: 1, endpointSecurity: .active)
        try record.accept(first, at: 100)
        #expect(record.current(at: 115) == first)
        #expect(record.current(at: 115.1) == nil)
        // A clock that reads earlier than the heartbeat is not trusted either.
        #expect(record.current(at: 99) == nil)

        #expect(throws: TaskPortGuardChannelError.outOfSequence(expected: 2, received: 3)) {
            try record.accept(TaskPortGuardHeartbeat(sequence: 3, endpointSecurity: .active), at: 101)
        }
        #expect(throws: TaskPortGuardChannelError.outOfSequence(expected: 2, received: 1)) {
            try record.accept(first, at: 101)
        }
        try record.accept(TaskPortGuardHeartbeat(sequence: 2, endpointSecurity: .active), at: 104)
        #expect(record.current(at: 119)?.sequence == 2)

        record.connectionEnded()
        #expect(record.current(at: 104) == nil)
        try record.accept(first, at: 105)
        #expect(record.current(at: 105) == first)
    }

    @Test func threeMissedHeartbeatsMakeItStale() {
        #expect(TaskPortGuardHeartbeatRecord.defaultStaleAfter == 3 * TaskPortGuardHeartbeat.interval)
    }
}
