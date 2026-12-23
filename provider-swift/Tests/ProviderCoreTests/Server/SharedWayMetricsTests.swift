import MLXLMCommon
import Testing
@testable import ProviderCore

@Suite struct SharedWayMetricsTests {
    @Test func eachWayAndSizeHasItsLineAndAnUnusedOneNone() {
        let text = SharedWayMetrics.render([
            (way: "jointCopy", bySize: [3: 40, 2: 7]), (way: "stepMasks", bySize: [:]), (way: "mixers", bySize: [6: 1]),
        ])
        #expect(text == """
            # TYPE cbv2_way_taken_total counter
            cbv2_way_taken_total{way="jointCopy",size="2"} 7
            cbv2_way_taken_total{way="jointCopy",size="3"} 40
            cbv2_way_taken_total{way="mixers",size="6"} 1

            """)
        #expect(SharedWayMetrics.render([(way: "head", bySize: [:])]).isEmpty)
    }

    @Test func theEnginesCountReachesTheText() throws {
        func count() -> UInt64 { CBv2WayCounts.bySize(.finalMixer)[15] ?? 0 }
        let before = count()
        CBv2WayCounts.took(.finalMixer, 15)
        #expect(count() > before)
        #expect(SharedWayMetrics.prometheusMetrics.contains("cbv2_way_taken_total{way=\"finalMixer\",size=\"15\"} "))
    }

    @Test func aWaysNameIsItsCaseNotAMeasurement() {
        for way in CBv2WayCounts.Way.allCases {
            #expect("\(way)".allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }, "\(way)")
        }
    }
}
