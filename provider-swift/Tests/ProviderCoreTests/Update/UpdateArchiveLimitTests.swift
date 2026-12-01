import Foundation
import Testing
@testable import ProviderCore

@Suite("Update archive size cap")
struct UpdateArchiveLimitTests {
    private func file(bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-archive-limit-\(UUID().uuidString).tar.gz")
        try Data(repeating: 0x1F, count: bytes).write(to: url)
        return url
    }

    @Test func anArchiveAboveTheCapIsRefused() throws {
        let over = try file(bytes: 101)
        defer { try? FileManager.default.removeItem(at: over) }
        #expect(!UpdateArchiveLimit.fits(over, maximumBytes: 100))
    }

    @Test func anArchiveAtOrBelowTheCapIsAccepted() throws {
        let at = try file(bytes: 100)
        let below = try file(bytes: 1)
        defer {
            try? FileManager.default.removeItem(at: at)
            try? FileManager.default.removeItem(at: below)
        }
        #expect(UpdateArchiveLimit.fits(at, maximumBytes: 100))
        #expect(UpdateArchiveLimit.fits(below, maximumBytes: 100))
        #expect(UpdateArchiveLimit.fits(at))
    }

    /// Real release archives are about 450 MB; the cap must never stop one.
    @Test func theCapIsFarAboveARealRelease() {
        #expect(UpdateArchiveLimit.maximumBytes >= 4 * 1024 * 1024 * 1024)
    }

    /// A size the system cannot read does not block an update; the hash and
    /// signature checks still apply.
    @Test func aMissingFileIsNotRefusedByTheCap() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-archive-limit-missing-\(UUID().uuidString)")
        #expect(UpdateArchiveLimit.fits(missing, maximumBytes: 0))
    }
}
