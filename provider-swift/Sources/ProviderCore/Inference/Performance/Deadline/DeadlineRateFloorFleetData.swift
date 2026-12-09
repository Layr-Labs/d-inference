// The shipped fleet table of `DeadlineRateFloor`: per model build and chip class,
// the p10 across Macs of each Mac's median isolated prefill rate, from a named
// fleet read. It is the one fleet reference deadline admission reads, and only as the
// contended-rate floor. Constants only. Rows are added only by diff to this
// file, from a reviewed build paper and with the owner's
// approval; every row must pass `DeadlineRateFloor.isValidFleetEntry`, checked by
// `DeadlineRateFloorTests`. Empty: no `fleet_floor` on any Mac.
enum DeadlineRateFloorFleetData {
    static let entries: [DeadlineRateFloor.FleetEntry] = []
}
