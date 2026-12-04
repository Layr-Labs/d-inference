import Foundation
import Testing
@testable import ProviderCore

/// Network serving needs libxpc to check who answers this process's service
/// lookups; a process in libsystem_kernel's build-chroot mode is refused
/// (`BootstrapLookupCheck`).
@Suite struct BootstrapLookupCheckTests {
    @Test func libsystemKernelsOwnRecordDecides() {
        for (value, marker) in [(String?.none, false), ("1", false), (nil, true), ("1", true)] {
            #expect(BootstrapLookupCheck.verdict(uncheckedFlag: true, environmentValue: value, markerExists: marker)
                        == .refuseUncheckedLookups)
            // The flag is fixed at process start; a variable set or a file made later does not change it.
            #expect(BootstrapLookupCheck.verdict(uncheckedFlag: false, environmentValue: value, markerExists: marker)
                        == .serve)
        }
    }

    @Test func withoutTheFlagTheStartInputsDecide() {
        #expect(BootstrapLookupCheck.verdict(uncheckedFlag: nil, environmentValue: "1", markerExists: false)
                    == .refuseUncheckedLookups)
        #expect(BootstrapLookupCheck.verdict(uncheckedFlag: nil, environmentValue: nil, markerExists: true)
                    == .refuseUncheckedLookups)
        // libsystem_kernel selects the mode only for exactly "1".
        for value in [nil, "", "0", "yes", "true", " 1", "1 "] {
            #expect(BootstrapLookupCheck.verdict(uncheckedFlag: nil, environmentValue: value, markerExists: false)
                        == .serve)
        }
    }

    @Test func thisTestProcessHasItsLookupsChecked() {
        // Started normally: libsystem_kernel recorded the checked mode (or exports no record on this macOS).
        #expect(BootstrapLookupCheck.uncheckedFlag() != true)
        #expect(BootstrapLookupCheck.live() == .serve)
        // The variable alone counts only where libsystem_kernel exports no record.
        let withVariable = BootstrapLookupCheck.live(environment: [BootstrapLookupCheck.environmentKey: "1"])
        #expect(withVariable == (BootstrapLookupCheck.uncheckedFlag() == nil ? .refuseUncheckedLookups : .serve))
    }
}
