import XCTest
@testable import ProviderCore

final class DataIndependentTimingAndSiliconFloorTests: XCTestCase {
    private enum TestError: Error { case unwind }

    func testLiveDITNestedScopesAndThrowRestore() throws {
        #if arch(arm64)
        guard DataIndependentTimingGuard.isHardwareSupported else {
            throw XCTSkip("ARM FEAT_DIT sysctl is unavailable")
        }
        let previous = DataIndependentTimingGuard.isActive
        XCTAssertThrowsError(try DataIndependentTimingGuard.withEnforcedDataIndependentTiming {
            XCTAssertTrue(DataIndependentTimingGuard.isActive)
            withDataIndependentTiming { XCTAssertTrue(DataIndependentTimingGuard.isActive) }
            XCTAssertTrue(DataIndependentTimingGuard.isActive)
            throw TestError.unwind
        }) { XCTAssertEqual($0 as? TestError, .unwind) }
        XCTAssertEqual(DataIndependentTimingGuard.isActive, previous)
        #else
        throw XCTSkip("ARM64 hardware required")
        #endif
    }

    func testEnforcedDITRequiresSupportBeforeRunningBody() throws {
        if DataIndependentTimingGuard.isHardwareSupported {
            let previous = DataIndependentTimingGuard.isActive
            let active = try DataIndependentTimingGuard.withEnforcedDataIndependentTiming {
                DataIndependentTimingGuard.isActive
            }
            XCTAssertTrue(active)
            XCTAssertEqual(DataIndependentTimingGuard.isActive, previous)
        } else {
            XCTAssertThrowsError(try DataIndependentTimingGuard.withEnforcedDataIndependentTiming {
                XCTFail("Unsupported hardware entered an enforced DIT scope")
            }) { XCTAssertEqual($0 as? DataIndependentTimingError, .unsupportedHardware) }
            XCTAssertEqual(withDataIndependentTiming { 17 }, 17)
        }
    }

    func testConfidentialFloorForGenerationsAndFeatureBit() {
        let generations: [AppleSiliconGeneration] = [.m1, .m2, .m3, .m4, .m5, .m6]
        for (index, generation) in generations.enumerated() {
            let model = "Mac\(index + 13),1"
            let brand = "Apple \(generation.wireName) Pro"
            XCTAssertEqual(AppleSiliconFloorEvaluator.generationFromHardwareModel(model), generation)
            XCTAssertEqual(AppleSiliconFloorEvaluator.generationFromBrandString(brand), generation)
            for dit in [true, false] {
                let result = AppleSiliconFloorEvaluator.evaluate(
                    hardwareModel: model, cpuBrandString: brand, featDITSupported: dit)
                XCTAssertEqual(result.generation, generation)
                XCTAssertEqual(result.isConfidentialEligible, index >= 2 && dit)
            }
        }
        XCTAssertEqual(AppleSiliconFloorEvaluator.generationFromHardwareModel("Mac19,2"), .m6)
        XCTAssertEqual(AppleSiliconFloorEvaluator.generationFromHardwareModel("MacBookPro18,3"), .m1)
        XCTAssertEqual(AppleSiliconFloorEvaluator.generationFromBrandString("Apple M50"), .unknown)
        XCTAssertFalse(AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac14,1", cpuBrandString: "Apple M5 Pro", featDITSupported: true).isConfidentialEligible)
        XCTAssertFalse(AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "", cpuBrandString: "", featDITSupported: true).isConfidentialEligible)
        for (model, brand) in [
            ("VirtualMac2,1", "Apple M4 (Virtual)"),
            ("Mac16,1", "Apple M4 (Virtual)"),
            ("Mac16,1", "VirtualApple @ 2.50GHz"),
            ("Mac16,1", ""),
            ("", "Apple M5 Pro"),
        ] {
            let assessment = AppleSiliconFloorEvaluator.evaluate(
                hardwareModel: model, cpuBrandString: brand, featDITSupported: true)
            XCTAssertEqual(assessment.generation, .unknown, "\(model) / \(brand)")
            XCTAssertFalse(assessment.isConfidentialEligible, "\(model) / \(brand)")
        }
    }

    func testLiveSiliconPostureAndM5ProDetection() throws {
        let live = AppleSiliconFloorEvaluator.detectLive()
        guard !live.cpuBrandString.isEmpty, !live.hardwareModel.isEmpty else { throw XCTSkip("Live sysctls unavailable") }
        XCTAssertEqual(live.featDITSupported, DataIndependentTimingGuard.isHardwareSupported)
        XCTAssertNotNil(AppleSiliconFloorEvaluator.localOSBuild())
        if live.cpuBrandString == "Apple M5 Pro" {
            XCTAssertEqual(live.generation, .m5)
            XCTAssertTrue(live.isConfidentialEligible)
        }
    }
}
