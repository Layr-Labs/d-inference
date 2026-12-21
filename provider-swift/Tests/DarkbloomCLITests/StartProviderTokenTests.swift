import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// `darkbloom start` registers with the saved provider token only when the configured coordinator issued it; otherwise
/// it registers without it and says how to link this Mac there. Each case runs in a child process over a temporary
/// provider home (`CLICommandSandbox`).
@Suite("start: the provider token goes only to its issuer")
struct StartProviderTokenTests {
    @Test func registrationCarriesTheTokenOnlyToItsIssuer() async {
        await #expect(processExitsWith: .success) {
            let sandbox = try CLICommandSandbox.enter()
            defer { sandbox.remove() }
            var said: [String] = []
            try sandbox.writeToken("eigeninference-pt-issued")
            #expect(Start.providerToken(for: "wss://coordinator.invalid/ws/provider", say: { said.append($0) })
                == "eigeninference-pt-issued")
            #expect(said.isEmpty)
            #expect(Start.providerToken(for: "wss://elsewhere.invalid/ws/provider", say: { said.append($0) }) == nil)
            #expect(said.count == 1 && said.first?.contains("saved login is for another coordinator") == true)
            #expect(!said.joined().contains("eigeninference-pt-issued"))
            try FileManager.default.removeItem(at: sandbox.tokenFile)
            said = []
            #expect(Start.providerToken(for: "wss://coordinator.invalid/ws/provider", say: { said.append($0) }) == nil)
            #expect(said.isEmpty, "no login, nothing to say")
        }
    }
}
