import Foundation

extension StandaloneServer {
    /// CLI-only opt-in; embedded/test servers never write the operator's state.
    public func startLifecycleControl(stateFile: URL = DaemonStateFile.path()) {
        startLifecycleControl(stateFile: stateFile, writeOnChange: LifecycleStateWriteGate.isEnabled())
    }

    /// `writeOnChange`: `LifecycleStateWriteGate` (`DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE`).
    /// The mailbox is read every 250 ms either way.
    func startLifecycleControl(stateFile: URL, writeOnChange: Bool) {
        guard lifecycleControlTask == nil, let identity = ProcessIdentity.current() else { return }
        let mailbox = LifecycleMailbox(identity: identity, directory: stateFile.deletingLastPathComponent().appendingPathComponent("lifecycle"))
        lifecycleControlTask = Task { [weak self] in
            var handled: String?
            var writes = LifecycleStateWriteGate(enabled: writeOnChange)
            while !Task.isCancelled {
                guard let self else { return }
                if let request = mailbox.readRequest(), request.id != handled, request.isValid(for: identity) {
                    handled = request.id
                    Task { _ = await self.drainForLifecycle(request) }
                }
                writes = await self.publishLifecycleControl(
                    identity: identity, mailbox: mailbox, stateFile: stateFile, writes: writes)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// Returns `writes` with this pass's writes recorded.
    private func publishLifecycleControl(
        identity: ProcessIdentity, mailbox: LifecycleMailbox, stateFile: URL,
        writes: LifecycleStateWriteGate
    ) async -> LifecycleStateWriteGate {
        var writes = writes
        let status = lifecycleStatus
        if writes.shouldWrite(status, now: Date().timeIntervalSince1970) {
            do { try mailbox.writeStatus(status) } catch { writes.statusWriteFailed() }
        }
        let runningRequests = await runningRequestsForState()
        let state = DaemonState(pid: identity.pid, processIdentity: identity, version: ProviderCore.version,
            writtenAt: Date().timeIntervalSince1970, startedAt: Double(identity.startTimeMicros) / 1_000_000,
            inferenceActive: responseTracker.activeCount > 0, runningRequests: runningRequests,
            lifecycle: lifecycleStatus)
        if writes.shouldWrite(state) {
            DaemonStateFile.write(state, to: stateFile)
        }
        return writes
    }
}
