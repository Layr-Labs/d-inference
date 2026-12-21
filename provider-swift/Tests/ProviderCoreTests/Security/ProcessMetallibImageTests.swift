import CryptoKit
import DarkbloomProcessHardening
import Darwin
import Foundation
import Testing

/// `ProcessMetallibImage`: the read-once bytes the provider and the cluster
/// worker give MLX, and their digest.
@Suite("process metallib image")
struct ProcessMetallibImageTests {
    private static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("metallib-image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test("the image holds the file's bytes and their digest, unchanged by later writes")
    func readOnce() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("mlx.metallib")
        let original = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try original.write(to: file)

        let image = try ProcessMetallibImage.read(file)
        #expect(image.bytes as Data == original)
        #expect(image.sha256 == Self.hex(original))
        #expect(image.sourceURL == file)

        // Rewrite the same file in place: anonymous pages do not follow it.
        let writer = try FileHandle(forWritingTo: file)
        try writer.write(contentsOf: Data(repeating: 0, count: original.count))
        try writer.close()
        #expect(image.bytes as Data == original)
        #expect(image.sha256 == Self.hex(original))
    }

    @Test("the bytes are read-only once hashed")
    func bytesAreReadOnly() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("mlx.metallib")
        try Data(repeating: 7, count: 3 * Int(getpagesize())).write(to: file)

        let image = try ProcessMetallibImage.read(file)
        var address = mach_vm_address_t(UInt(bitPattern: image.bytes.bytes))
        var size: mach_vm_size_t = 0
        var info = vm_region_basic_info_data_64_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_region_basic_info_data_64_t>.size / MemoryLayout<Int32>.size)
        var object: mach_port_t = 0
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                mach_vm_region(mach_task_self_, &address, &size, VM_REGION_BASIC_INFO_64, $0, &count, &object)
            }
        }
        #expect(result == KERN_SUCCESS)
        #expect(info.protection & VM_PROT_WRITE == 0)
        #expect(info.protection & VM_PROT_READ != 0)
    }

    @Test("a symbolic link resolves to the file it names")
    func resolvesSymbolicLink() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("real.metallib")
        try Data("library".utf8).write(to: file)
        let link = root.appendingPathComponent("mlx.metallib")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        #expect(try ProcessMetallibImage.read(link).sourceURL == file)
    }

    @Test("a missing, empty, oversized or non-regular source is refused")
    func refusesUnusableSources() throws {
        let root = try Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appendingPathComponent("empty.metallib")
        try Data().write(to: empty)
        let large = root.appendingPathComponent("large.metallib")
        try Data(repeating: 1, count: 4097).write(to: large)

        #expect(throws: ProcessMetallibImage.ReadError.unreadable) {
            try ProcessMetallibImage.read(root.appendingPathComponent("missing.metallib"))
        }
        #expect(throws: ProcessMetallibImage.ReadError.unreadable) { try ProcessMetallibImage.read(root) }
        #expect(throws: ProcessMetallibImage.ReadError.empty) { try ProcessMetallibImage.read(empty) }
        #expect(throws: ProcessMetallibImage.ReadError.tooLarge) {
            try ProcessMetallibImage.read(large, maximumBytes: 4096)
        }
        #expect(try ProcessMetallibImage.read(large, maximumBytes: 4097).bytes.length == 4097)
    }

    @Test("MLX's own order: beside the executable, then Resources/")
    func locatesLikeMLX() throws {
        let executable = URL(fileURLWithPath: "/Applications/Darkbloom.app/Contents/Helpers/darkbloom-cluster-worker")
        let colocated = URL(fileURLWithPath: "/Applications/Darkbloom.app/Contents/Helpers/mlx.metallib")
        let resources = URL(fileURLWithPath: "/Applications/Darkbloom.app/Contents/Helpers/Resources/mlx.metallib")
        #expect(ProcessMetallibImage.locate(besideExecutable: executable, fileExists: { _ in true }) == colocated)
        #expect(ProcessMetallibImage.locate(besideExecutable: executable, fileExists: { $0 == resources }) == resources)
        #expect(ProcessMetallibImage.locate(besideExecutable: executable, fileExists: { _ in false }) == nil)
    }
}
