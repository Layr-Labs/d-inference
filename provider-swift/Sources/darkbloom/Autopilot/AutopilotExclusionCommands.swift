// Copyright © 2026 Eigen Labs.

import ArgumentParser
import Foundation
import ProviderCore

extension Autopilot {
    /// Ends Autopilot's exclusions on this Mac (`AutopilotExclusions`). It
    /// changes the store under its lock, as the running provider does, which
    /// reads the change at its next policy refresh or capacity tick and lists
    /// the model again.
    struct ClearExclusion: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "clear-exclusion",
            abstract: "Let Autopilot bring back a model it is keeping off this Mac.")
        @Argument(help: "The model to bring back.") var model: String?
        @Flag(help: "Bring back every model Autopilot is keeping off.") var all = false

        mutating func validate() throws {
            guard all != (model != nil) else { throw ValidationError("Name one model, or pass --all.") }
        }

        mutating func run() throws {
            let target = model
            let clearAll = all
            let left = AutopilotExclusionStore.update(at: AutopilotExclusionStore.path(),
                nowMs: Int64(Date().timeIntervalSince1970 * 1_000)) { value in
                if clearAll { value.clear() } else if let target { value.remove([target]) }
            }
            print(clearAll ? "Autopilot keeps no model off this Mac now."
                : "Autopilot may bring \(target ?? "") back.")
            if !left.expiresAtMs.isEmpty {
                print("Still kept off: \(left.expiresAtMs.keys.sorted().joined(separator: ", "))")
            }
        }
    }
}
