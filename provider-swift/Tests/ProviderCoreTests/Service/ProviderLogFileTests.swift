import Darwin
import Foundation
import Testing
@testable import ProviderCore

/// `~/.darkbloom/provider.log` is owner-only: the install creates it so, and the serving process restricts the file
/// behind its own standard streams (`ProviderLogFile`).
@Suite struct ProviderLogFileTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("provider-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func theInstallCreatesItOwnerOnlyAndRestrictsAnEarlierOne() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("provider.log")
        #expect(ProviderLogFile.permissions(at: log) == nil)
        #expect(ProviderLogFile.prepare(at: log))
        #expect(ProviderLogFile.permissions(at: log) == 0o600)

        #expect(chmod(log.path, 0o644) == 0)
        try Data("earlier lines\n".utf8).write(to: log)
        #expect(ProviderLogFile.prepare(at: log))
        #expect(ProviderLogFile.permissions(at: log) == 0o600)
        #expect(try String(contentsOf: log, encoding: .utf8) == "earlier lines\n", "nothing is truncated")
    }

    @Test func aLinkIsLeftAlone() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("elsewhere.log")
        try Data().write(to: target)
        #expect(chmod(target.path, 0o644) == 0)
        let log = root.appendingPathComponent("provider.log")
        try FileManager.default.createSymbolicLink(at: log, withDestinationURL: target)
        #expect(!ProviderLogFile.prepare(at: log))
        #expect(ProviderLogFile.permissions(at: target) == 0o644)
    }

    @Test func aFIFOIsRefusedWithoutWaitingForAReader() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("provider.log")
        #expect(mkfifo(log.path, 0o644) == 0)
        #expect(!ProviderLogFile.prepare(at: log))
        #expect(ProviderLogFile.permissions(at: log) == 0o644)
    }

    @Test func aStreamIsRestrictedOnlyWhenItIsThisUsersRegularFile() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("stream.log")
        let descriptor = open(log.path, O_WRONLY | O_CREAT, 0o644)
        #expect(descriptor >= 0); defer { close(descriptor) }
        #expect(fchmod(descriptor, 0o644) == 0)
        #expect(ProviderLogFile.restrict(descriptor))
        #expect(ProviderLogFile.permissions(at: log) == 0o600)

        var ends: [Int32] = [0, 0]
        #expect(pipe(&ends) == 0); defer { close(ends[0]); close(ends[1]) }
        #expect(!ProviderLogFile.restrict(ends[1]), "a pipe is not a log file")
        #expect(ProviderLogFile.isOwnerOnly(0o600) && !ProviderLogFile.isOwnerOnly(0o640))
    }
}
