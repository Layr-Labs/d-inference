import Foundation
import Testing

@testable import ProviderCore
@testable import darkbloom

/// `StartupModelReads` around the service: which starts load model by model,
/// and how long a tool setup waits for the local API of one.
@Suite("start: loading model by model")
struct ModelByModelStartTests {
    private static let on = [
        StartupReadOnce.environmentKey: "1", RegistrationRead.environmentKey: "1", StartupModelReads.environmentKey: "1",
    ]
    private static let models = ["fixture/one", "fixture/two"].map {
        ModelInfo(id: $0, modelType: "gpt_oss", sizeBytes: 1, estimatedMemoryGb: 1)
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<String> = []
        var all: Set<String> { lock.withLock { ids } }
        func add(_ id: String) { lock.withLock { _ = ids.insert(id) } }
    }

    @Test("only with all three switches; whether files stay in the file cache is still asked for all chosen models together")
    func whichStarts() throws {
        let asked = Asked()
        func read(_ environment: [String: String]) -> RegistrationRead? {
            Start.registrationRead(
                of: Self.models, autopilot: .init(), environment: environment, verifiedWeightHashesFile: nil,
                resolveLocalPath: { id in
                    asked.add(id)
                    return nil
                })
        }
        let modelByModel = read(Self.on)
        #expect(modelByModel?.loadsModelByModel == true)
        _ = modelByModel?.makeReadOnce()
        #expect(asked.all == Set(Self.models.map(\.id)))
        let listOnly = read(Self.on.merging([StartupModelReads.environmentKey: "0"]) { $1 })
        #expect(listOnly?.loadsModelByModel == false)
        for key in [StartupReadOnce.environmentKey, RegistrationRead.environmentKey] {
            let without = read(Self.on.merging([key: "0"]) { $1 })
            #expect(without == nil, "\(key)")
        }
    }

    @Test("a tool setup beside Darkbloom waits 10 s longer for the local API, and as long as before without the switch")
    func howLongToolsWait() {
        #expect(Start.toolWaitSecondsBesideDarkbloom(environment: Self.on) == 40)
        #expect(Start.toolWaitSecondsBesideDarkbloom(environment: [:]) == 30)
        #expect(Start.toolWaitSeconds == 30)
    }
}
