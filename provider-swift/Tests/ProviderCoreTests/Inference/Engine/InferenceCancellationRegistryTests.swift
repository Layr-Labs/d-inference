import Foundation
import Testing
@testable import ProviderCore

@Test func cancellationRegistryCancelsAndRemovesTokenSynchronously() {
    let registry = InferenceCancellationRegistry()
    let token = registry.register(requestId: "req-1")

    #expect(registry.activeRequestIds == ["req-1"])
    #expect(registry.token(for: "req-1") === token)
    #expect(!token.isCancelled)
    let reason = CoordinatorCancelReason(code: "client_gone", paid: false)
    #expect(registry.cancel(requestId: "req-1", cause: .coordinatorCancel(reason)))
    #expect(token.isCancelled)
    #expect(token.endCause == .coordinatorCancel(reason))
    #expect(registry.activeRequestIds.isEmpty)
    #expect(!registry.cancel(requestId: "req-1"))
}

@Test func cancellationRegistryHandlesConcurrentRegisterCancelFinish() async {
    let registry = InferenceCancellationRegistry()
    await withTaskGroup(of: Void.self) { group in
        for i in 0..<64 {
            let id = "req-\(i)"
            group.addTask {
                let token = registry.register(requestId: id)
                #expect(registry.token(for: id) != nil)
                if i.isMultiple(of: 2) {
                    _ = registry.cancel(requestId: id)
                    #expect(token.isCancelled)
                } else {
                    registry.finish(requestId: id)
                    #expect(!token.isCancelled)
                }
            }
        }
    }
    #expect(registry.activeRequestIds.isEmpty)
}
