// The W2s table of `DeadlineRateFloor` (P-A2): per model build and chip class,
// the p10 across Macs of each Mac's median isolated prefill rate, from GO 2838
// R2. It is the one fleet reference deadline admission reads, and only as the
// contended-rate floor. Constants only. Rows are added only by diff to this
// file, from R2's build paper passed by both reviewers and with the owner's
// word; every row must pass `DeadlineRateFloor.isValidFleetEntry`, checked by
// `DeadlineRateFloorTests`. Empty: no W2s floor on any Mac.
enum DeadlineRateFloorFleetData {
    static let entries: [DeadlineRateFloor.FleetEntry] = []
}
