import Foundation
import XCTest

@testable import ProviderCore

final class CoordinatorCachePolicyVectorTests: XCTestCase {
    func testCoordinatorBodiesSelectExpectedStorageTiers() throws {
        struct Vector: Decodable {
            let name: String
            let body: String
            let ssd: Bool
            let ramOnlyWithTier: Bool
        }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let file = root.appendingPathComponent("fixtures/aci-cache-policy/v1/attempts.json")
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: file))
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let decoded = try JSONDecoder().decode(SealedPrefixCacheMetadata.BodyProbe.self, from: Data(vector.body.utf8))
            var submission = PrefixCacheSubmissionPolicy(cachePolicy: decoded.cachePolicy.narrowed(by: .default))
            XCTAssertEqual(submission.usesSSDTier, vector.ssd, vector.name)
            XCTAssertFalse(submission.usesMemoryOnlyTier, vector.name)
            XCTAssertEqual(submission.cacheEnabled(true), vector.ssd, vector.name)
            submission.memoryOnlyTierAvailable = true
            XCTAssertEqual(submission.usesMemoryOnlyTier, vector.ramOnlyWithTier, vector.name)
            XCTAssertTrue(submission.cacheEnabled(true), vector.name)
            let unscoped = RemotePrefixCacheContext(cacheScope: nil, cacheReceiptNonce: nil).applying(sealed: decoded.value)
            XCTAssertFalse(submission.cacheEnabled(unscoped.cacheEnabled), vector.name)
            let scoped = RemotePrefixCacheContext(cacheScope: "test-account", cacheReceiptNonce: "test-attempt").applying(sealed: decoded.value)
            XCTAssertTrue(submission.cacheEnabled(scoped.cacheEnabled), vector.name)
        }
    }
}
