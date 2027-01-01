import Testing

@testable import ProviderCore

@Suite("New Mac chip detection")
struct HardwareDetectorTests {
    @Test func m5DesktopVariants() {
        #expect(parseChipIdentity("Apple M5 Pro") == (.m5, .pro))
        #expect(parseChipIdentity("Apple M5 Max") == (.m5, .max))
        #expect(parseChipIdentity("Apple M5 Ultra") == (.m5, .ultra))
        #expect(lookupBandwidth(family: .m5, tier: .ultra, gpuCores: 64) == 1200)
        #expect(lookupBandwidth(family: .m5, tier: .ultra, gpuCores: 80) == 1200)
    }

    @Test func m6MiniUsesConservativeProfile() {
        #expect(parseChipIdentity("Apple M6") == (.m6, .base))
        #expect(lookupBandwidth(family: .m6, tier: .base, gpuCores: 12) == 153)
        #expect(peakFp16Flops(family: .m6, tier: .base, gpuCores: 12) == 0)
    }

    @Test func aFullReadingIsTakenOnceAndAnIncompleteOneAgain() throws {
        struct Unread: Error {}
        let memory = HardwareMemory()
        var readings = 0
        func hardware(gpuCores: UInt32) throws -> HardwareInfo {
            try memory.hardware {
                readings += 1
                return HardwareInfo(
                    machineModel: "Mac", chipName: "Apple M5 Ultra", chipFamily: .m5, chipTier: .ultra,
                    memoryGb: 512, memoryAvailableGb: 508,
                    cpuCores: CpuCores(total: 36, performance: 24, efficiency: 12),
                    gpuCores: gpuCores, memoryBandwidthGbs: 1200)
            }
        }
        #expect(throws: Unread.self) { try memory.hardware { throw Unread() } }
        #expect(try hardware(gpuCores: 0).gpuCores == 0)
        #expect(try hardware(gpuCores: 80).gpuCores == 80)
        #expect(readings == 2)
        #expect(try hardware(gpuCores: 64).gpuCores == 80)
        #expect(readings == 2)
    }
}
