import Foundation
import ProviderCore

/// The residency and dispatch line appended to the user-initiated `darkbloom report`, from the daemon's own state
/// file: the models it advertised, selected and held warm, its latest unload decisions and their causes, the model and
/// time of its last model-load failure (never the message), whether the coordinator link was up and when the
/// coordinator last sent work, and the requests served. The provider's own log lines about loads, unloads and
/// requests are private info lines that unified logging keeps only in memory, so without this line a report cannot
/// tell a load failure from a request failure from no dispatch. All times are absolute epoch seconds. A model ID is
/// included only when this provider advertised it to the coordinator, which already knows those IDs, and it is a
/// printable catalog-style ID (no path, no URL). Others are counted: a model loaded only on this Mac never leaves it
/// by name.
enum ReportResidencyEvidence {
    struct Snapshot: Encodable {
        let source = "darkbloom.residency_state"
        let state: String
        let version: String?
        let writtenAt: Double?
        let advertisedModels: [String]?
        let selectedModels: [String]?
        let warmModels: [String]?
        let recentUnloads: [Unload]?
        let lastModelLoadFailure: LoadFailure?
        let coordinatorConnected: Bool?
        let coordinatorLastRequestAt: Double?
        let requestsServed: UInt64?
        let unshownModels: Int?

        struct Unload: Encodable { let model: String; let cause: String; let at: Double }
        struct LoadFailure: Encodable { let model: String; let at: Double }
    }

    /// What the command prints while it collects, so the operator sees the line is part of the report.
    static let summary = "Residency: one line from the provider's state (advertised, selected and warm models; "
        + "recent unloads and causes; last model-load failure model and time; last coordinator request time)"

    /// One NDJSON line. `state` is "present", or "absent" when no daemon state file could be read.
    static func line(state: DaemonState?) -> Data {
        let snapshot: Snapshot
        if let state {
            var hidden = 0
            let advertisedSet = Set(state.advertisedModels ?? [])
            func mayName(_ id: String) -> Bool { advertisedSet.contains(id) && isSafeToShow(id) }
            func ids(_ list: [String]?) -> [String]? {
                guard let list else { return nil }
                let shown = list.filter(mayName)
                hidden += list.count - shown.count
                return shown.sorted()
            }
            let advertised = ids(state.advertisedModels)
            let selected = ids(state.servingSelection)
            let warm = ids(state.warmModels)
            let unloads = state.recentUnloads.map { records in
                records.compactMap { record -> Snapshot.Unload? in
                    guard mayName(record.model) else { hidden += 1; return nil }
                    return .init(model: record.model, cause: ResidencyUnloadCause(rawValue: record.cause)?.rawValue
                        ?? "other", at: record.at)
                }
            }
            let failure = state.lastModelLoadError.flatMap { error -> Snapshot.LoadFailure? in
                guard mayName(error.model) else { hidden += 1; return nil }
                return .init(model: error.model, at: error.at)
            }
            snapshot = Snapshot(
                state: "present", version: state.version, writtenAt: state.writtenAt, advertisedModels: advertised,
                selectedModels: selected, warmModels: warm, recentUnloads: unloads, lastModelLoadFailure: failure,
                coordinatorConnected: state.coordinatorConnection?.connected,
                coordinatorLastRequestAt: state.coordinatorConnection?.lastRequestAt,
                requestsServed: state.stats.requestsServed, unshownModels: hidden)
        } else {
            snapshot = Snapshot(
                state: "absent", version: nil, writtenAt: nil, advertisedModels: nil, selectedModels: nil,
                warmModels: nil, recentUnloads: nil, lastModelLoadFailure: nil, coordinatorConnected: nil,
                coordinatorLastRequestAt: nil, requestsServed: nil, unshownModels: nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard var data = try? encoder.encode(snapshot) else { return Data() }
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// An ALLOW pattern for catalog-style model IDs, `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}(/[A-Za-z0-9][A-Za-z0-9._-]{0,127})?$`
    /// without "..": a name, or an organization and a name, each starting with a letter or digit (at most 193 bytes).
    /// Anything else (a path, a URL, an address, a query, whitespace, control or non-ASCII characters) is only
    /// counted in `unshown_models`.
    static func isSafeToShow(_ id: String) -> Bool {
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(segments.count), !id.contains("..") else { return false }
        for (index, segment) in segments.enumerated() {
            let bytes = Array(segment.utf8)
            guard (1...(index == 0 ? 64 : 128)).contains(bytes.count), isAlphanumeric(bytes[0]),
                  bytes.allSatisfy({ isAlphanumeric($0) || [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-")].contains($0) })
            else { return false }
        }
        return true
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}
