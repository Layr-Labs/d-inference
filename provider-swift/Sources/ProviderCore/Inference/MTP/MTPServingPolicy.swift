import Foundation

/// The MTP settings coordinator serving reads.
///
/// The coordinator knows a served model by its target weight hash; nothing it
/// checks names a drafter or an acceptance rule. Exact acceptance keeps a draft
/// only when it equals the target's own token, so the answer follows the
/// target's distribution whatever the drafter proposes. Typical acceptance also
/// keeps drafts the target merely finds plausible, so its answers depend on the
/// drafter. A catalog assistant is verified against its catalog manifest on
/// every resolve, and an embedded head ships inside the target checkpoint.
///
/// Coordinator serving (`ProviderLoop`, its unified local endpoint included)
/// therefore reads neither local-only setting: not `mtp_drafter_path` (it
/// drafts with the catalog assistant or the embedded head, or target-only) and
/// not `mtp_acceptance` / `mtp_acceptance_by_model` (it accepts exactly). The
/// local server (`darkbloom start --local`) honours both.
enum MTPServingPolicy {
    /// `backend` as coordinator serving reads it: no drafter path and no
    /// acceptance setting, which resolves to exact for every model.
    static func coordinatorServing(_ backend: BackendSettings) -> BackendSettings {
        var served = backend
        served.mtpDrafterPath = nil
        served.mtpAcceptance = nil
        served.mtpAcceptanceByModel = [:]
        return served
    }

    /// The local-only settings in `backend` that would change what coordinator
    /// serving does, as config keys, for one startup warning: a drafter path,
    /// and each acceptance value naming `typical`. Empty when none is set.
    static func ignoredSettings(_ backend: BackendSettings) -> [String] {
        var ignored: [String] = []
        if backend.mtpDrafterPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            ignored.append("mtp_drafter_path")
        }
        if let global = backend.mtpAcceptance, namesTypical(global) {
            ignored.append("mtp_acceptance")
        }
        for (modelID, value) in backend.mtpAcceptanceByModel.sorted(by: { $0.key < $1.key })
        where namesTypical(value) {
            ignored.append("mtp_acceptance_by_model.\(modelID)")
        }
        return ignored
    }

    private static func namesTypical(_ value: String) -> Bool {
        if case .typical = MTPAcceptancePolicy.parse(value) { return true }
        return false
    }
}
