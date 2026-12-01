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

    /// A size the system cannot read is refused: the cap fails closed.
    @Test func aFileWhoseSizeCannotBeReadIsRefused() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-archive-limit-missing-\(UUID().uuidString)")
        #expect(!UpdateArchiveLimit.fits(missing))
        #expect(!UpdateArchiveLimit.fits(missing, maximumBytes: .max))
    }

    /// A declared length above the cap is refused before the download.
    @Test func aDeclaredLengthAboveTheCapIsRefused() {
        #expect(!UpdateArchiveLimit.allows(declaredLength: 101, maximumBytes: 100))
        #expect(!UpdateArchiveLimit.allows(declaredLength: UpdateArchiveLimit.maximumBytes + 1))
    }

    /// A declared length at or below the cap is accepted, and an unknown one
    /// (`-1`) is left to the size check after the download.
    @Test func aDeclaredLengthAtOrBelowTheCapOrUnknownIsAccepted() {
        #expect(UpdateArchiveLimit.allows(declaredLength: 100, maximumBytes: 100))
        #expect(UpdateArchiveLimit.allows(declaredLength: 0, maximumBytes: 100))
        #expect(UpdateArchiveLimit.allows(declaredLength: -1, maximumBytes: 100))
        #expect(UpdateArchiveLimit.allows(declaredLength: 450 * 1024 * 1024))
    }
}
