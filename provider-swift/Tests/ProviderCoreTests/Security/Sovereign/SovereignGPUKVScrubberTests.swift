#if canImport(Metal)
import Metal
import XCTest
@testable import ProviderCore

final class SovereignGPUKVScrubberTests: XCTestCase, @unchecked Sendable {
    func testEventFencesSharedAndPrivateGPUReadback() async throws {
        let device = try metalDevice()
        let scrubber = try SovereignGPUKVScrubber(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let shared = try buffer(on: device)
        let privateBuffer = try buffer(on: device, options: .storageModePrivate)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
        blit.fill(buffer: shared, range: 0..<shared.length, value: 0xd7)
        blit.fill(buffer: privateBuffer, range: 0..<privateBuffer.length, value: 0xe9)
        blit.endEncoding()
        try await commit(command)

        let ticket = try XCTUnwrap(scrubber.scrubAsync(buffers: [shared, privateBuffer]))
        let privateReadback = try buffer(on: device)
        let sharedReadback = try buffer(on: device)
        let read = try XCTUnwrap(queue.makeCommandBuffer())
        ticket.encodeWait(on: read)
        let copy = try XCTUnwrap(read.makeBlitCommandEncoder())
        copy.copy(from: privateBuffer, sourceOffset: 0, to: privateReadback, destinationOffset: 0, size: privateBuffer.length)
        copy.copy(from: shared, sourceOffset: 0, to: sharedReadback, destinationOffset: 0, size: shared.length)
        copy.endEncoding()
        try await commit(read)
        try await ticket.wait()
        XCTAssertTrue(ticket.isCompleted)
        XCTAssertGreaterThanOrEqual(ticket.event.signaledValue, ticket.signalValue)
        XCTAssertTrue(bytes(in: sharedReadback).allSatisfy { $0 == 0 })
        XCTAssertTrue(bytes(in: privateReadback).allSatisfy { $0 == 0 })
    }

    func testSliceValidationAndPartialScrub() async throws {
        let device = try metalDevice()
        let scrubber = try SovereignGPUKVScrubber(device: device)
        let shared = try buffer(on: device)
        memset(shared.contents(), 0xa5, shared.length)
        let slice = SovereignGPUBufferSlice(buffer: shared, range: 16..<80)
        let invalid = SovereignGPUBufferSlice(buffer: shared, range: -1..<16)
        XCTAssertThrowsError(try scrubber.scrubAsync(slices: [slice, invalid])) {
            XCTAssertEqual($0 as? SovereignGPUHygieneError,
                           .invalidRange(offset: -1, length: 17, bufferLength: shared.length))
        }
        try await scrubber.drainPendingScrubs()
        XCTAssertTrue(bytes(in: shared).allSatisfy { $0 == 0xa5 })

        let ticket = try XCTUnwrap(scrubber.scrubAsync(slices: [slice]))
        try await ticket.wait()
        let read = bytes(in: shared)
        XCTAssertTrue(read[..<16].allSatisfy { $0 == 0xa5 })
        XCTAssertTrue(read[16..<80].allSatisfy { $0 == 0 })
        XCTAssertTrue(read[80...].allSatisfy { $0 == 0xa5 })
    }

    func testRecyclerAndSandboxHandoffDrain() async throws {
        let device = try metalDevice()
        let scrubber = try SovereignGPUKVScrubber(device: device)
        let recycler = SovereignGPUKVBlockRecycler(scrubber: scrubber)
        let shared = try buffer(on: device)
        memset(shared.contents(), 0xa5, shared.length)
        try recycler.releaseForScrub(shared)
        let gpuWork = try XCTUnwrap(recycler.acquireForGPUWork())
        XCTAssertTrue(gpuWork.buffer === shared)
        try await gpuWork.ticket.wait()
        XCTAssertTrue(bytes(in: gpuWork.buffer).allSatisfy { $0 == 0 })

        memset(shared.contents(), 0x9b, shared.length)
        try recycler.releaseForScrub(shared)
        let verified = try await recycler.acquireVerifiedZeroed()
        XCTAssertTrue(verified === shared)
        XCTAssertTrue(bytes(in: try XCTUnwrap(verified)).allSatisfy { $0 == 0 })
        XCTAssertNil(recycler.acquireForGPUWork())

        let earlier = try buffer(on: device)
        memset(earlier.contents(), 0x5b, earlier.length)
        let pending = try XCTUnwrap(scrubber.scrubAsync(buffers: [earlier]))
        memset(shared.contents(), 0x8b, shared.length)
        try await scrubber.scrubForSandboxHandoff(buffers: [shared])
        try await pending.wait()
        XCTAssertTrue(bytes(in: earlier).allSatisfy { $0 == 0 })
        XCTAssertTrue(bytes(in: shared).allSatisfy { $0 == 0 })
    }

    private func metalDevice() throws -> any MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        return device
    }

    private func buffer(on device: any MTLDevice, options: MTLResourceOptions = .storageModeShared) throws -> any MTLBuffer {
        try XCTUnwrap(device.makeBuffer(length: 256, options: options))
    }

    private func bytes(in buffer: any MTLBuffer) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: buffer.contents(), count: buffer.length))
    }

    private func commit(_ command: any MTLCommandBuffer, isolation: isolated (any Actor)? = #isolation) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            command.addCompletedHandler { finished in
                if finished.status == .completed {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: SovereignGPUHygieneError.gpuExecutionFailed(
                        finished.error?.localizedDescription ?? "Test command did not complete"))
                }
            }
            command.commit()
        }
    }
}
#endif
